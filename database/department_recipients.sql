CREATE TABLE inventory_private.department_recipients (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 department_id uuid NOT NULL REFERENCES inventory_private.departments_v1(id),
 name text NOT NULL CHECK(char_length(btrim(name)) BETWEEN 1 AND 80),
 active boolean NOT NULL DEFAULT true
);
CREATE UNIQUE INDEX department_recipients_name_idx ON inventory_private.department_recipients
 (department_id,lower(regexp_replace(btrim(name),'[[:space:]]+',' ','g')));
ALTER TABLE inventory_private.department_recipients ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON inventory_private.department_recipients FROM PUBLIC,anon,authenticated;
-- Keep the identity snapshot on the ledger, even after a directory entry is disabled.
ALTER TABLE public.stock_issues ADD COLUMN recipient_id uuid;

CREATE FUNCTION inventory_private.manage_department_recipients(p_department_id uuid,p_id uuid DEFAULT NULL,p_name text DEFAULT NULL,p_active boolean DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor_role text:=inventory_private.active_role(); result jsonb; changed uuid;
BEGIN
 IF auth.uid() IS NULL OR NOT COALESCE(actor_role IN ('admin','warehouse'),false) THEN
  RAISE EXCEPTION 'غير مصرح بعرض المستلمين' USING ERRCODE='42501';
 END IF;
 IF NOT EXISTS(SELECT 1 FROM inventory_private.departments_v1 WHERE id=p_department_id AND active) THEN
  RAISE EXCEPTION 'اختر قسمًا فعالًا' USING ERRCODE='22023';
 END IF;
 IF p_name IS NOT NULL OR p_active IS NOT NULL THEN
  IF actor_role<>'admin' THEN RAISE EXCEPTION 'إدارة الأسماء للمدير فقط' USING ERRCODE='42501';END IF;
  IF p_name IS NOT NULL AND char_length(btrim(p_name)) NOT BETWEEN 1 AND 80 THEN
   RAISE EXCEPTION 'أدخل اسمًا بين حرف واحد و٨٠ حرفًا' USING ERRCODE='22023';
  END IF;
  IF p_id IS NULL THEN
   INSERT INTO inventory_private.department_recipients(department_id,name) VALUES(p_department_id,btrim(p_name));
  ELSE
   UPDATE inventory_private.department_recipients SET name=COALESCE(btrim(p_name),name),active=COALESCE(p_active,active)
    WHERE id=p_id AND department_id=p_department_id RETURNING id INTO changed;
   IF changed IS NULL THEN RAISE EXCEPTION 'المستلم غير موجود بهذا القسم' USING ERRCODE='22023';END IF;
  END IF;
 END IF;
 SELECT COALESCE(jsonb_agg(jsonb_build_object('id',id,'name',name,'active',active) ORDER BY active DESC,name),'[]') INTO result
 FROM inventory_private.department_recipients WHERE department_id=p_department_id AND (active OR actor_role='admin');
 RETURN result;
END $$;

CREATE FUNCTION inventory_private.issue_to_recipient(p_request_id uuid,p_warehouse_id uuid,p_product_id uuid,p_quantity numeric,p_department_id uuid,p_recipient_id uuid,p_reason text,p_note text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE person text; old_issue public.stock_issues%ROWTYPE; result jsonb;
BEGIN
 IF auth.uid() IS NULL OR NOT COALESCE(inventory_private.active_role() IN ('admin','warehouse'),false) THEN
  RAISE EXCEPTION 'غير مصرح بالصرف' USING ERRCODE='42501';
 END IF;
 IF p_request_id IS NULL OR p_recipient_id IS NULL THEN RAISE EXCEPTION 'اختر مستلمًا من القسم' USING ERRCODE='22023';END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(p_request_id::text,3));
 SELECT * INTO old_issue FROM public.stock_issues WHERE id=p_request_id;
 IF FOUND THEN
  IF old_issue.recipient_id IS DISTINCT FROM p_recipient_id THEN RAISE EXCEPTION 'رقم الطلب مستخدم' USING ERRCODE='22023';END IF;
  person:=old_issue.received_by_name;
 ELSE
  SELECT name INTO person FROM inventory_private.department_recipients
   WHERE id=p_recipient_id AND department_id=p_department_id AND active FOR SHARE;
  IF person IS NULL THEN RAISE EXCEPTION 'اختر مستلمًا فعالًا من القسم نفسه' USING ERRCODE='22023';END IF;
 END IF;
 result:=inventory_private.issue_stock_to_department_v1(p_request_id,p_warehouse_id,p_product_id,p_quantity,person,p_department_id,p_reason,p_note);
 IF NOT COALESCE((result->>'replayed')::boolean,false) THEN
  UPDATE public.stock_issues SET recipient_id=p_recipient_id WHERE id=p_request_id;
 END IF;
 RETURN result||jsonb_build_object('recipient_name',person);
END $$;

CREATE FUNCTION public.manage_department_recipients(p_department_id uuid,p_id uuid DEFAULT NULL,p_name text DEFAULT NULL,p_active boolean DEFAULT NULL)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$
 SELECT inventory_private.manage_department_recipients(p_department_id,p_id,p_name,p_active)
$$;
CREATE FUNCTION public.issue_to_recipient(p_request_id uuid,p_warehouse_id uuid,p_product_id uuid,p_quantity numeric,p_department_id uuid,p_recipient_id uuid,p_reason text,p_note text)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$
 SELECT inventory_private.issue_to_recipient(p_request_id,p_warehouse_id,p_product_id,p_quantity,p_department_id,p_recipient_id,p_reason,p_note)
$$;
REVOKE ALL ON FUNCTION public.manage_department_recipients(uuid,uuid,text,boolean),inventory_private.manage_department_recipients(uuid,uuid,text,boolean),public.issue_to_recipient(uuid,uuid,uuid,numeric,uuid,uuid,text,text),inventory_private.issue_to_recipient(uuid,uuid,uuid,numeric,uuid,uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.manage_department_recipients(uuid,uuid,text,boolean),inventory_private.manage_department_recipients(uuid,uuid,text,boolean),public.issue_to_recipient(uuid,uuid,uuid,numeric,uuid,uuid,text,text),inventory_private.issue_to_recipient(uuid,uuid,uuid,numeric,uuid,uuid,text,text) TO authenticated;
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
 'stock_issues',COALESCE((SELECT jsonb_agg(((to_jsonb(i)-'department_name'-'request_payload'-'recipient_id')||CASE WHEN i.department_name IS NOT NULL THEN jsonb_build_object('department_name',i.department_name) ELSE '{}'::jsonb END||CASE WHEN i.request_payload IS NOT NULL THEN jsonb_build_object('request_payload',i.request_payload) ELSE '{}'::jsonb END||CASE WHEN i.recipient_id IS NOT NULL THEN jsonb_build_object('recipient_id',i.recipient_id) ELSE '{}'::jsonb END) ORDER BY id) FROM public.stock_issues i),'[]'::jsonb)) INTO d;
 SELECT jsonb_object_agg(key,jsonb_array_length(value)) INTO counts FROM jsonb_each(d);
 RETURN jsonb_build_object('backup_version',3,'source','Sumer Rest Inventory',
 'project_ref','zplrwgngaoyqyuvklnlq','scope','inventory_data','created_at',statement_timestamp(),
 'counts',counts,'checksum',encode(sha256(convert_to(d::text,'UTF8')),'hex'),'data',d);
END $function$

;
