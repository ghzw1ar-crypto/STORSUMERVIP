CREATE TABLE inventory_private.departments_v1(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),name text NOT NULL UNIQUE CHECK(length(btrim(name)) BETWEEN 1 AND 80),active boolean NOT NULL DEFAULT true);
ALTER TABLE inventory_private.departments_v1 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON inventory_private.departments_v1 FROM PUBLIC,anon,authenticated;
INSERT INTO inventory_private.departments_v1(name) VALUES('القسم الغربي'),('القسم الشرقي'),('قسم المشويات'),('قسم المطبخ');
ALTER TABLE public.stock_issues ADD COLUMN department_name text, ADD COLUMN request_payload jsonb;
CREATE FUNCTION inventory_private.inventory_departments_v1(p_name text DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE result jsonb;
BEGIN
 IF auth.uid() IS NULL OR COALESCE(inventory_private.active_role() IN ('admin','warehouse','viewer'),false)=false THEN RAISE EXCEPTION 'غير مصرح' USING ERRCODE='42501';END IF;
 IF p_name IS NOT NULL THEN
  IF inventory_private.active_role()<>'admin' THEN RAISE EXCEPTION 'إضافة الأقسام متاحة للمدير فقط' USING ERRCODE='42501';END IF;
  IF length(btrim(p_name)) NOT BETWEEN 1 AND 80 THEN RAISE EXCEPTION 'اسم القسم مطلوب وبحد أقصى 80 حرفًا' USING ERRCODE='22023';END IF;
  INSERT INTO inventory_private.departments_v1(name) VALUES(btrim(p_name)) ON CONFLICT(name) DO UPDATE SET active=true;
 END IF;
 SELECT COALESCE(jsonb_agg(jsonb_build_object('id',id,'name',name) ORDER BY name),'[]') INTO result FROM inventory_private.departments_v1 WHERE active;
 RETURN result;
END $$;
CREATE FUNCTION public.inventory_departments_v1(p_name text DEFAULT NULL) RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT inventory_private.inventory_departments_v1(p_name) $$;
CREATE FUNCTION inventory_private.issue_stock_to_department_v1(p_request_id uuid,p_warehouse_id uuid,p_product_id uuid,p_quantity numeric,p_received_by_name text,p_department_id uuid,p_reason text,p_note text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE dept text; current_qty numeric; product_name text; price numeric; payload jsonb; prior public.stock_issues%ROWTYPE;
BEGIN
 IF auth.uid() IS NULL OR COALESCE(inventory_private.active_role() IN ('admin','warehouse'),false)=false THEN RAISE EXCEPTION 'غير مصرح بالصرف' USING ERRCODE='42501';END IF;
 IF p_request_id IS NULL OR nullif(btrim(p_received_by_name),'') IS NULL OR p_quantity IS NULL OR p_quantity<=0 OR p_quantity::text IN ('NaN','Infinity','-Infinity') THEN RAISE EXCEPTION 'اسم المستلم والكمية الصحيحة مطلوبان' USING ERRCODE='22023';END IF;
 payload:=jsonb_build_object('warehouse',p_warehouse_id,'product',p_product_id,'quantity',p_quantity,'receiver',btrim(p_received_by_name),'department',p_department_id,'reason',p_reason,'note',p_note);
 PERFORM pg_advisory_xact_lock(hashtextextended(p_request_id::text,3));
 SELECT * INTO prior FROM public.stock_issues WHERE id=p_request_id;
 IF FOUND THEN
  IF prior.issued_by IS DISTINCT FROM auth.uid() OR prior.request_payload IS DISTINCT FROM payload THEN RAISE EXCEPTION 'رقم الطلب مستخدم' USING ERRCODE='22023';END IF;
  RETURN jsonb_build_object('success',true,'replayed',true,'department',prior.department_name);
 END IF;
 SELECT name INTO dept FROM inventory_private.departments_v1 WHERE id=p_department_id AND active;
 IF dept IS NULL THEN RAISE EXCEPTION 'اختر قسمًا من القائمة المحددة' USING ERRCODE='22023';END IF;
 -- Lock product first, matching receipt/count approval lock ordering.
 SELECT name,unit_price INTO product_name,price FROM public.products WHERE id=p_product_id AND active FOR SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION 'الصنف غير موجود أو غير فعال' USING ERRCODE='22023';END IF;
 SELECT quantity INTO current_qty FROM public.stock WHERE warehouse_id=p_warehouse_id AND product_id=p_product_id FOR UPDATE;
 IF NOT FOUND OR current_qty<p_quantity THEN RAISE EXCEPTION 'الكمية غير كافية' USING ERRCODE='22023';END IF;
 UPDATE public.stock SET quantity=quantity-p_quantity,updated_at=clock_timestamp() WHERE warehouse_id=p_warehouse_id AND product_id=p_product_id;
 INSERT INTO public.stock_issues(id,warehouse_id,product_id,quantity,received_by_name,department_name,reason,note,issued_by,unit_price_snapshot,request_payload)
 VALUES(p_request_id,p_warehouse_id,p_product_id,p_quantity,btrim(p_received_by_name),dept,COALESCE(p_reason,'صرف لقسم'),'القسم: '||dept||CASE WHEN nullif(btrim(p_note),'') IS NOT NULL THEN E'\n'||p_note ELSE '' END,auth.uid(),price,payload);
 RETURN jsonb_build_object('success',true,'replayed',false,'remaining',current_qty-p_quantity,'department',dept);
END $$;
CREATE FUNCTION public.issue_stock_to_department_v1(p_request_id uuid,p_warehouse_id uuid,p_product_id uuid,p_quantity numeric,p_received_by_name text,p_department_id uuid,p_reason text,p_note text)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT inventory_private.issue_stock_to_department_v1(p_request_id,p_warehouse_id,p_product_id,p_quantity,p_received_by_name,p_department_id,p_reason,p_note) $$;
REVOKE ALL ON FUNCTION inventory_private.inventory_departments_v1(text),public.inventory_departments_v1(text),inventory_private.issue_stock_to_department_v1(uuid,uuid,uuid,numeric,text,uuid,text,text),public.issue_stock_to_department_v1(uuid,uuid,uuid,numeric,text,uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION inventory_private.inventory_departments_v1(text),public.inventory_departments_v1(text),inventory_private.issue_stock_to_department_v1(uuid,uuid,uuid,numeric,text,uuid,text,text),public.issue_stock_to_department_v1(uuid,uuid,uuid,numeric,text,uuid,text,text) TO authenticated;
-- Retire the old client endpoint that omitted the required department.
REVOKE EXECUTE ON FUNCTION public.issue_stock(uuid,uuid,numeric,text,text),inventory_private.issue_stock(uuid,uuid,numeric,text,text) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE VIEW public.stock_movements WITH (security_invoker=true) AS
 SELECT r.id,r.warehouse_id,r.product_id,'receipt'::text AS movement_type,r.quantity,NULL::numeric AS unit_price,r.received_by,NULL::text AS received_by_name,NULL::text AS reason,NULL::text AS issued_by,r.note,r.created_at,NULL::text AS department_name FROM public.stock_receipts r
 UNION ALL
 SELECT i.id,i.warehouse_id,i.product_id,'issue'::text,i.quantity,i.unit_price_snapshot,NULL::uuid,i.received_by_name,i.reason,i.issued_by::text,i.note,i.created_at,i.department_name FROM public.stock_issues i;
NOTIFY pgrst,'reload schema';
CREATE OR REPLACE FUNCTION inventory_private.export_inventory_v3()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE d jsonb; counts jsonb;
BEGIN
 PERFORM inventory_private.require_backup_admin();
 -- A single SELECT uses one MVCC snapshot for all five authoritative tables.
 SELECT jsonb_build_object(
 'products',COALESCE((SELECT jsonb_agg(to_jsonb(p) ORDER BY id) FROM public.products p),'[]'::jsonb),
 'warehouses',COALESCE((SELECT jsonb_agg(to_jsonb(w) ORDER BY id) FROM public.warehouses w),'[]'::jsonb),
 'stock',COALESCE((SELECT jsonb_agg(to_jsonb(s) ORDER BY id) FROM public.stock s),'[]'::jsonb),
 'stock_receipts',COALESCE((SELECT jsonb_agg(to_jsonb(r) ORDER BY id) FROM public.stock_receipts r),'[]'::jsonb),
 'stock_issues',COALESCE((SELECT jsonb_agg(((to_jsonb(i)-'department_name'-'request_payload')||CASE WHEN i.department_name IS NOT NULL THEN jsonb_build_object('department_name',i.department_name) ELSE '{}'::jsonb END||CASE WHEN i.request_payload IS NOT NULL THEN jsonb_build_object('request_payload',i.request_payload) ELSE '{}'::jsonb END) ORDER BY id) FROM public.stock_issues i),'[]'::jsonb)) INTO d;
 SELECT jsonb_object_agg(key,jsonb_array_length(value)) INTO counts FROM jsonb_each(d);
 RETURN jsonb_build_object('backup_version',3,'source','Sumer Rest Inventory',
 'project_ref','zplrwgngaoyqyuvklnlq','scope','inventory_data','created_at',statement_timestamp(),
 'counts',counts,'checksum',encode(sha256(convert_to(d::text,'UTF8')),'hex'),'data',d);
END $function$

;
