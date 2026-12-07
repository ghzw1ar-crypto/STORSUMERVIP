CREATE INDEX stock_receipts_issue_return_idx ON public.stock_receipts((request_payload->>'issue_id'))
 WHERE request_payload->>'kind'='issue_return';

CREATE FUNCTION inventory_private.issue_return_v1(
 p_action text,p_issue_id uuid,p_request_id uuid DEFAULT NULL,p_quantity numeric DEFAULT NULL,p_reason text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' SET lock_timeout='5s' AS $$
DECLARE
 actor uuid:=auth.uid(); original public.stock_issues%ROWTYPE; item public.products%ROWTYPE;
 prior public.stock_receipts%ROWTYPE; balance numeric; returned numeric; unit_name text; price numeric;
 note text; payload jsonb; factor numeric;
BEGIN
 IF actor IS NULL OR NOT COALESCE(inventory_private.active_role() IN ('admin','warehouse'),false) THEN
  RAISE EXCEPTION 'إرجاع البضاعة متاح للمدير وأمين المخزن' USING ERRCODE='42501';
 END IF;
 IF p_issue_id IS NULL OR p_action IS NULL OR p_action NOT IN ('get','save') THEN
  RAISE EXCEPTION 'حدد حركة الصرف' USING ERRCODE='22023';
 END IF;
 IF p_action='save' THEN
  IF p_request_id IS NULL OR p_quantity IS NULL OR p_quantity<=0 OR p_quantity::text IN ('NaN','Infinity','-Infinity')
   OR nullif(btrim(p_reason),'') IS NULL OR length(btrim(p_reason))>500 THEN
   RAISE EXCEPTION 'أدخل كمية موجبة وسبب الإرجاع' USING ERRCODE='22023';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(p_request_id::text,33));
  SELECT * INTO prior FROM public.stock_receipts WHERE id=p_request_id;
  IF FOUND THEN
   IF prior.received_by IS DISTINCT FROM actor OR prior.request_payload->>'kind' IS DISTINCT FROM 'issue_return'
    OR prior.request_payload->>'issue_id' IS DISTINCT FROM p_issue_id::text
    OR (prior.request_payload->>'quantity')::numeric IS DISTINCT FROM p_quantity
    OR prior.request_payload->>'reason' IS DISTINCT FROM btrim(p_reason) THEN
    RAISE EXCEPTION 'رقم الإرجاع مستخدم لطلب آخر' USING ERRCODE='22023';
   END IF;
   RETURN jsonb_build_object('success',true,'replayed',true,'return_id',prior.id,'created_at',prior.created_at);
  END IF;
 END IF;
 SELECT i.* INTO original FROM public.stock_issues i WHERE i.id=p_issue_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'حركة الصرف غير موجودة' USING ERRCODE='22023'; END IF;
 IF p_action='save' THEN
  -- Match correction and issue lock order: product, stock, then the ledger row.
  SELECT p.* INTO item FROM public.products p WHERE p.id=original.product_id FOR SHARE;
  IF NOT FOUND OR NOT item.active THEN
   RAISE EXCEPTION 'الصنف معطّل أو غير متاح للإرجاع' USING ERRCODE='22023';
  END IF;
  SELECT s.quantity INTO balance FROM public.stock s
    WHERE s.product_id=original.product_id AND s.warehouse_id=original.warehouse_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'تعذر العثور على رصيد الصنف في مخزن الصرف' USING ERRCODE='22023'; END IF;
  SELECT i.* INTO original FROM public.stock_issues i WHERE i.id=p_issue_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'حركة الصرف غير موجودة' USING ERRCODE='22023'; END IF;
 ELSE
  SELECT p.* INTO item FROM public.products p WHERE p.id=original.product_id;
 END IF;
 IF COALESCE(original.department_name,'')='' AND (
    btrim(COALESCE(original.reason,'')) IN ('جرد فعلي','تسوية جرد','تسوية جرد فعلي')
    OR btrim(COALESCE(original.note,'')) ~ '^(تسوية (جلسة )?جرد|جلسة جرد|الجرد الفعلي|جرد فعلي)($|[ :])'
 ) THEN RAISE EXCEPTION 'الإرجاع متاح لحركات الصرف من المخزن' USING ERRCODE='22023'; END IF;
 unit_name:=COALESCE(original.unit_snapshot,item.unit);
 factor:=COALESCE(original.stock_quantity_factor,1);
 price:=COALESCE(original.unit_price_exact,original.unit_price_snapshot);
 SELECT COALESCE(sum(r.quantity),0) INTO returned FROM public.stock_receipts r
  WHERE r.request_payload->>'kind'='issue_return' AND r.request_payload->>'issue_id'=p_issue_id::text;
 IF p_action='get' THEN
  RETURN jsonb_build_object('name',item.name,'unit',unit_name,'issued',original.quantity,'returned',returned,
    'returnable',GREATEST(0,original.quantity-returned),'unit_price',price,'department',original.department_name,
    'recipient',original.received_by_name,'active',item.active);
 END IF;
 IF price IS NULL THEN
  RAISE EXCEPTION 'سعر الصرف الأصلي غير مسجّل. راجع الحركة قبل الإرجاع' USING ERRCODE='22023';
 END IF;
 IF p_quantity>original.quantity-returned THEN
  RAISE EXCEPTION 'المتاح للإرجاع % % من هذه الحركة',GREATEST(0,original.quantity-returned),unit_name USING ERRCODE='22023';
 END IF;
 IF unit_name IS DISTINCT FROM item.unit AND NOT COALESCE(original.stock_quantity_factor>0,false) THEN
  RAISE EXCEPTION 'تغيّرت وحدة الصنف عن حركة الصرف. راجع إعدادات الصنف قبل الإرجاع' USING ERRCODE='22023';
 END IF;
 IF (item.unit IN ('حبة','كرتون','كيس','علبة','صندوق') AND p_quantity*factor<>trunc(p_quantity*factor)) THEN
  RAISE EXCEPTION 'كمية الإرجاع يجب أن تعطي عددًا صحيحًا من %',item.unit USING ERRCODE='22023';
 END IF;
 payload:=jsonb_build_object('kind','issue_return','issue_id',p_issue_id,'quantity',p_quantity,'reason',btrim(p_reason),
  'department_name',original.department_name,'received_by_name',original.received_by_name,'recipient_id',original.recipient_id);
 note:='مرتجع صرف'||CASE WHEN nullif(original.department_name,'') IS NOT NULL THEN ' · '||original.department_name ELSE '' END||E'\n'||btrim(p_reason);
 UPDATE public.stock SET quantity=quantity+p_quantity*factor,updated_at=clock_timestamp()
  WHERE product_id=original.product_id AND warehouse_id=original.warehouse_id;
 INSERT INTO public.stock_receipts(id,warehouse_id,product_id,quantity,received_by,note,unit_price_snapshot,request_payload,unit_snapshot,stock_quantity_factor)
 VALUES(p_request_id,original.warehouse_id,original.product_id,p_quantity,actor,note,price,payload,unit_name,original.stock_quantity_factor)
 RETURNING * INTO prior;
 RETURN jsonb_build_object('success',true,'replayed',false,'return_id',prior.id,'created_at',prior.created_at,
  'returnable',original.quantity-returned-p_quantity,'unit',unit_name);
END $$;

CREATE FUNCTION public.issue_return_v1(p_action text,p_issue_id uuid,p_request_id uuid DEFAULT NULL,p_quantity numeric DEFAULT NULL,p_reason text DEFAULT NULL)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$
 SELECT inventory_private.issue_return_v1(p_action,p_issue_id,p_request_id,p_quantity,p_reason)
$$;
REVOKE ALL ON FUNCTION public.issue_return_v1(text,uuid,uuid,numeric,text),
 inventory_private.issue_return_v1(text,uuid,uuid,numeric,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.issue_return_v1(text,uuid,uuid,numeric,text),
 inventory_private.issue_return_v1(text,uuid,uuid,numeric,text) TO authenticated;

CREATE OR REPLACE FUNCTION inventory_private.correct_movement_v1(p_action text, p_table text, p_id uuid, p_quantity numeric DEFAULT NULL::numeric, p_token text DEFAULT NULL::text, p_request_id uuid DEFAULT NULL::uuid, p_reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET lock_timeout TO '5s'
AS $function$
DECLARE row_data jsonb; original jsonb; prior inventory_private.movement_corrections_v1%ROWTYPE; stock_id uuid; stock_qty numeric; delta numeric; old_qty numeric; history jsonb; actor text; return_total numeric; issue_record public.stock_issues%ROWTYPE;
BEGIN
 IF auth.uid() IS NULL OR COALESCE(inventory_private.active_role()='admin',false)=false THEN RAISE EXCEPTION 'تصحيح العمليات متاح للمدير فقط' USING ERRCODE='42501';END IF;
 IF p_table IS NULL OR p_table NOT IN ('stock_issues','stock_receipts') OR p_id IS NULL THEN RAISE EXCEPTION 'عملية غير صالحة' USING ERRCODE='22023';END IF;
 EXECUTE format('SELECT to_jsonb(x) FROM public.%I x WHERE id=$1',p_table) INTO original USING p_id;
 IF original IS NULL THEN RAISE EXCEPTION 'العملية غير موجودة' USING ERRCODE='22023';END IF;
 IF p_action='get' THEN
 SELECT COALESCE(jsonb_agg(to_jsonb(x) ORDER BY created_at DESC),'[]') INTO history FROM (SELECT old_quantity,new_quantity,reason,actor_name,created_at FROM inventory_private.movement_corrections_v1 WHERE table_name=p_table AND movement_id=p_id ORDER BY created_at DESC LIMIT 10)x;
 RETURN jsonb_build_object('record',original,'stock_factor',COALESCE((original->>'stock_quantity_factor')::numeric,1),'token',md5(original::text),'product',(SELECT to_jsonb(p) FROM public.products p WHERE id=(original->>'product_id')::uuid),'stock',(SELECT quantity FROM public.stock WHERE product_id=(original->>'product_id')::uuid AND warehouse_id=(original->>'warehouse_id')::uuid),'history',history);
 END IF;
 IF p_action IS DISTINCT FROM 'save' OR p_request_id IS NULL OR p_quantity IS NULL OR p_quantity<0 OR p_quantity::text IN ('NaN','Infinity','-Infinity') OR nullif(btrim(p_reason),'') IS NULL THEN RAISE EXCEPTION 'الكمية الصحيحة وسبب التصحيح مطلوبان' USING ERRCODE='22023';END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(p_request_id::text,4));
 PERFORM 1 FROM public.products WHERE id=(original->>'product_id')::uuid FOR SHARE;
 SELECT id,quantity INTO stock_id,stock_qty FROM public.stock WHERE product_id=(original->>'product_id')::uuid AND warehouse_id=(original->>'warehouse_id')::uuid FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'سجل المخزون غير موجود' USING ERRCODE='22023';END IF;
 EXECUTE format('SELECT to_jsonb(x) FROM public.%I x WHERE id=$1 FOR UPDATE',p_table) INTO row_data USING p_id;
 IF row_data IS NULL OR row_data->>'product_id' IS DISTINCT FROM original->>'product_id' OR row_data->>'warehouse_id' IS DISTINCT FROM original->>'warehouse_id' THEN RAISE EXCEPTION 'تغيرت العملية. أعد فتحها' USING ERRCODE='40001';END IF;
 SELECT * INTO prior FROM inventory_private.movement_corrections_v1 WHERE id=p_request_id;
 IF FOUND THEN
 IF prior.actor_id<>auth.uid() OR prior.table_name<>p_table OR prior.movement_id<>p_id OR prior.new_quantity<>p_quantity OR prior.reason<>btrim(p_reason) OR (row_data->>'quantity')::numeric<>p_quantity THEN RAISE EXCEPTION 'تغير طلب التصحيح. أعد فتح العملية' USING ERRCODE='40001';END IF;
 RETURN jsonb_build_object('success',true,'replayed',true,'remaining',stock_qty);
 END IF;
 IF p_token IS DISTINCT FROM md5(row_data::text) THEN RAISE EXCEPTION 'عدّل مستخدم آخر العملية أو استُعيدت نسخة. أعد فتحها' USING ERRCODE='40001';END IF;
 IF p_table='stock_issues' THEN
  SELECT COALESCE(sum(r.quantity),0) INTO return_total FROM public.stock_receipts r
   WHERE r.request_payload->>'kind'='issue_return' AND r.request_payload->>'issue_id'=p_id::text;
  IF p_quantity<return_total THEN
   RAISE EXCEPTION 'لا يمكن تصحيح الصرف إلى أقل من الكمية المرتجعة (%)',return_total USING ERRCODE='22023';
  END IF;
 ELSIF row_data->'request_payload'->>'kind'='issue_return' THEN
  SELECT i.* INTO issue_record FROM public.stock_issues i WHERE i.id=(row_data->'request_payload'->>'issue_id')::uuid FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'حركة الصرف الأصلية للمرتجع غير موجودة' USING ERRCODE='22023'; END IF;
  SELECT COALESCE(sum(r.quantity),0) INTO return_total FROM public.stock_receipts r
   WHERE r.request_payload->>'kind'='issue_return' AND r.request_payload->>'issue_id'=issue_record.id::text AND r.id<>p_id;
  IF p_quantity+return_total>issue_record.quantity THEN
   RAISE EXCEPTION 'تصحيح المرتجع يتجاوز الكمية المصروفة' USING ERRCODE='22023';
  END IF;
 END IF;
 old_qty:=(row_data->>'quantity')::numeric;
 delta:=(p_quantity-old_qty)*COALESCE((row_data->>'stock_quantity_factor')::numeric,1)*CASE WHEN p_table='stock_receipts' THEN 1 ELSE -1 END;
 IF stock_qty+delta<0 THEN RAISE EXCEPTION 'التصحيح سيجعل المخزون سالبًا. الرصيد الحالي % والفارق %',stock_qty,delta USING ERRCODE='22023';END IF;
 UPDATE public.stock SET quantity=quantity+delta,updated_at=clock_timestamp() WHERE id=stock_id;
 EXECUTE format('UPDATE public.%I SET quantity=$1 WHERE id=$2',p_table) USING p_quantity,p_id;
 SELECT COALESCE(NULLIF(full_name,''),'مدير') INTO actor FROM public.user_roles WHERE user_id=auth.uid();
 INSERT INTO inventory_private.movement_corrections_v1(id,table_name,movement_id,old_quantity,new_quantity,reason,actor_id,actor_name,before_record) VALUES(p_request_id,p_table,p_id,old_qty,p_quantity,btrim(p_reason),auth.uid(),actor,row_data);
 RETURN jsonb_build_object('success',true,'replayed',false,'remaining',stock_qty+delta);
END $function$;

CREATE OR REPLACE FUNCTION public.search_inventory_operations(p_from timestamp with time zone, p_until timestamp with time zone, p_query text DEFAULT ''::text, p_kind text DEFAULT ''::text, p_before_at timestamp with time zone DEFAULT NULL::timestamp with time zone, p_before_id uuid DEFAULT NULL::uuid, p_before_table text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
 actor_role text := public.current_user_role();
 result jsonb;
BEGIN
 IF NOT COALESCE(actor_role IN ('admin','warehouse','viewer'),false) THEN
   RAISE EXCEPTION 'الحساب لا يملك صلاحية قراءة العمليات' USING ERRCODE='42501';
 END IF;
 IF p_from IS NULL OR p_until IS NULL OR p_from>=p_until OR length(COALESCE(p_query,''))>160
    OR p_kind IS NULL OR p_kind NOT IN ('','issue','receipt','adjustment','return')
    OR (p_before_at IS NOT NULL AND (p_before_id IS NULL OR p_before_table IS NULL OR p_before_table NOT IN ('stock_issues','stock_receipts'))) THEN
   RAISE EXCEPTION 'تحقق من تواريخ البحث ونوع العملية' USING ERRCODE='22023';
 END IF;

 WITH terms AS (
   SELECT term FROM regexp_split_to_table(
     lower(translate(btrim(COALESCE(p_query,'')),'٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹','01234567890123456789')),
     '[[:space:]]+'
   ) AS t(term) WHERE term<>''
 ), ledger AS (
   SELECT i.id,i.created_at,i.product_id,i.quantity,COALESCE(i.unit_price_exact,i.unit_price_snapshot) AS unit_price_snapshot,i.note,i.unit_snapshot,NULL::jsonb AS package_receipt,
          i.received_by_name,i.department_name,i.reason,'stock_issues' AS table_name,'issue' AS movement_type,NULL::text AS original_issue_id
   FROM public.stock_issues i WHERE i.created_at>=p_from AND i.created_at<p_until AND p_kind NOT IN ('receipt','return')
   UNION ALL
   SELECT r.id,r.created_at,r.product_id,r.quantity,r.unit_price_snapshot,r.note,r.unit_snapshot,r.package_receipt,
          r.request_payload->>'received_by_name',r.request_payload->>'department_name',
          CASE WHEN r.request_payload->>'kind'='issue_return' THEN r.request_payload->>'reason' END,
          'stock_receipts',CASE WHEN r.request_payload->>'kind'='issue_return' THEN 'return' ELSE 'receipt' END,
          CASE WHEN r.request_payload->>'kind'='issue_return' THEN r.request_payload->>'issue_id' END
   FROM public.stock_receipts r WHERE r.created_at>=p_from AND r.created_at<p_until AND p_kind<>'issue'
 ), matching AS NOT MATERIALIZED (
   SELECT l.id,l.created_at,l.quantity,l.unit_price_snapshot,l.note,l.received_by_name,l.department_name,l.reason,
          l.package_receipt,l.original_issue_id,l.table_name AS "table",l.movement_type,k.kind,
          jsonb_build_object('name',p.name,'barcode',p.barcode,'unit',COALESCE(l.unit_snapshot,p.unit)) AS product
   FROM ledger l
   LEFT JOIN public.products p ON p.id=l.product_id
   CROSS JOIN LATERAL (
     SELECT CASE WHEN l.movement_type<>'return' AND COALESCE(l.department_name,'')='' AND (
        btrim(COALESCE(l.reason,'')) IN ('جرد فعلي','تسوية جرد','تسوية جرد فعلي')
        OR btrim(COALESCE(l.note,'')) ~ '^(تسوية (جلسة )?جرد|جلسة جرد|الجرد الفعلي|جرد فعلي)($|[ :])'
       ) THEN 'adjustment' ELSE l.movement_type END AS kind
   ) k
   WHERE (p_kind='' OR k.kind=p_kind)
   AND NOT EXISTS (
     SELECT 1 FROM terms t WHERE strpos(
       lower(translate(concat_ws(' ',p.name,p.barcode,l.received_by_name,l.department_name),
                       '٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹','01234567890123456789')),t.term
     )=0
   )
 ), page AS MATERIALIZED (
   SELECT * FROM matching m WHERE p_before_at IS NULL
       OR (m.created_at,m.id,m."table") < (p_before_at,p_before_id,p_before_table)
   ORDER BY m.created_at DESC,m.id DESC,m."table" DESC LIMIT 51
 )
 SELECT jsonb_build_object(
   'role',actor_role,
   'rows',(SELECT COALESCE(jsonb_agg(to_jsonb(w) ORDER BY w.created_at DESC,w.id DESC,w."table" DESC),'[]'::jsonb)
           FROM (SELECT * FROM page ORDER BY created_at DESC,id DESC,"table" DESC LIMIT 50) w),
   'has_more',(SELECT count(*)>50 FROM page),
   'counts',CASE WHEN p_before_at IS NULL THEN (
      SELECT jsonb_build_object('total',count(*),'issue',count(*) FILTER(WHERE kind='issue'),
         'receipt',count(*) FILTER(WHERE kind='receipt'),'return',count(*) FILTER(WHERE kind='return'),'adjustment',count(*) FILTER(WHERE kind='adjustment')) FROM matching
   ) ELSE NULL END
 ) INTO result;
 RETURN result;
END $function$;

CREATE OR REPLACE VIEW public.stock_movements WITH (security_invoker=true) AS
SELECT r.id,
    r.warehouse_id,
    r.product_id,
    CASE WHEN r.request_payload->>'kind'='issue_return' THEN 'return' ELSE 'receipt' END AS movement_type,
    r.quantity,
    NULL::numeric AS unit_price,
    r.received_by,
    (r.request_payload->>'received_by_name') AS received_by_name,
    CASE WHEN r.request_payload->>'kind'='issue_return' THEN r.request_payload->>'reason' END AS reason,
    NULL::text AS issued_by,
    r.note,
    r.created_at,
    (r.request_payload->>'department_name') AS department_name,
    r.unit_snapshot,
    r.unit_price_snapshot AS unit_price_exact
   FROM stock_receipts r
UNION ALL
 SELECT i.id,
    i.warehouse_id,
    i.product_id,
    'issue'::text AS movement_type,
    i.quantity,
    i.unit_price_snapshot AS unit_price,
    NULL::uuid AS received_by,
    i.received_by_name,
    i.reason,
    i.issued_by::text AS issued_by,
    i.note,
    i.created_at,
    i.department_name,
    i.unit_snapshot,
    i.unit_price_exact
   FROM stock_issues i;
NOTIFY pgrst,'reload schema';
