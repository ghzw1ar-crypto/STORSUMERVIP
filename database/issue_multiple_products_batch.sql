CREATE TABLE inventory_private.issue_batches_v1 (
 id uuid PRIMARY KEY,
 actor_id uuid NOT NULL,
 payload jsonb NOT NULL,
 result jsonb NOT NULL
);
ALTER TABLE inventory_private.issue_batches_v1 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE inventory_private.issue_batches_v1 FROM PUBLIC,anon,authenticated;

CREATE FUNCTION inventory_private.save_issue_batch_v1(
 p_request_id uuid,p_warehouse_id uuid,p_department_id uuid,p_recipient_id uuid,
 p_items jsonb,p_reason text,p_note text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' SET lock_timeout='5s' AS $$
DECLARE
 actor uuid:=auth.uid(); payload jsonb; prior inventory_private.issue_batches_v1%ROWTYPE;
 line record; issued jsonb; lines jsonb:='[]'; answer jsonb;
 available numeric; item_name text; item_unit text; price numeric;
 batch_note text; department text; recipient text;
BEGIN
 IF actor IS NULL OR NOT COALESCE(inventory_private.active_role() IN ('admin','warehouse'),false) THEN
  RAISE EXCEPTION 'ليس لديك صلاحية الصرف' USING ERRCODE='42501';
 END IF;
 IF p_request_id IS NULL OR p_warehouse_id IS NULL OR p_department_id IS NULL OR p_recipient_id IS NULL
    OR jsonb_typeof(p_items) IS DISTINCT FROM 'array' OR length(COALESCE(p_note,''))>1000 THEN
  RAISE EXCEPTION 'تحقق من المخزن والقسم والمستلم والأصناف والملاحظات' USING ERRCODE='22023';
 END IF;
 IF jsonb_array_length(p_items) NOT BETWEEN 1 AND 50 THEN
  RAISE EXCEPTION 'أضف من صنف واحد إلى ٥٠ صنفًا للسند' USING ERRCODE='22023';
 END IF;
 payload:=jsonb_build_object('warehouse',p_warehouse_id,'department',p_department_id,'recipient',p_recipient_id,
                             'items',p_items,'reason',p_reason,'note',p_note);
 PERFORM pg_advisory_xact_lock(hashtextextended(p_request_id::text,17));
 SELECT * INTO prior FROM inventory_private.issue_batches_v1 WHERE id=p_request_id;
 IF FOUND THEN
  IF prior.actor_id IS DISTINCT FROM actor OR prior.payload IS DISTINCT FROM payload THEN
   RAISE EXCEPTION 'رقم السند مستخدم لطلب آخر' USING ERRCODE='22023';
  END IF;
  RETURN prior.result||jsonb_build_object('replayed',true);
 END IF;

 IF EXISTS(SELECT 1 FROM jsonb_array_elements(p_items) AS item(value)
           WHERE jsonb_typeof(value) IS DISTINCT FROM 'object'
              OR jsonb_typeof(value->'product_id') IS DISTINCT FROM 'string'
              OR (value->>'product_id') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
              OR jsonb_typeof(value->'quantity') IS DISTINCT FROM 'number') THEN
  RAISE EXCEPTION 'راجع الأصناف والكميات في السند' USING ERRCODE='22023';
 END IF;
 IF (SELECT count(DISTINCT i.product_id) FROM jsonb_to_recordset(p_items) i(product_id uuid))
     <>jsonb_array_length(p_items) THEN
  RAISE EXCEPTION 'أدرج كل صنف مرة واحدة في السند' USING ERRCODE='22023';
 END IF;

 SELECT d.name INTO department FROM inventory_private.departments_v1 d WHERE d.id=p_department_id AND d.active FOR SHARE;
 SELECT r.name INTO recipient FROM inventory_private.department_recipients r
 WHERE r.id=p_recipient_id AND r.department_id=p_department_id AND r.active FOR SHARE;
 IF department IS NULL OR recipient IS NULL THEN
  RAISE EXCEPTION 'اختر مستلمًا فعالًا من القسم نفسه' USING ERRCODE='22023';
 END IF;

 -- Take product locks before stock locks and use the same product order in every batch.
 PERFORM p.id FROM public.products p JOIN jsonb_to_recordset(p_items) i(product_id uuid) ON i.product_id=p.id
 ORDER BY p.id FOR SHARE OF p;
 batch_note:='سند صرف #'||p_request_id::text||CASE WHEN nullif(btrim(p_note),'') IS NULL THEN '' ELSE E'\n'||btrim(p_note) END;
 FOR line IN
  SELECT (value->>'product_id')::uuid AS product_id,(value->>'quantity')::numeric AS quantity,ord
  FROM jsonb_array_elements(p_items) WITH ORDINALITY AS i(value,ord) ORDER BY 1
 LOOP
  SELECT p.name,p.unit INTO item_name,item_unit FROM public.products p WHERE p.id=line.product_id AND p.active;
  IF NOT FOUND THEN RAISE EXCEPTION 'أحد أصناف السند غير فعّال. راجع قائمة الأصناف.' USING ERRCODE='22023'; END IF;
  IF line.quantity<=0 OR (btrim(item_unit) IN ('حبة','كرتون','كيس','علبة','صندوق') AND line.quantity<>trunc(line.quantity)) THEN
   RAISE EXCEPTION 'الكمية غير صالحة للصنف «%»',item_name USING ERRCODE='22023';
  END IF;
  SELECT s.quantity INTO available FROM public.stock s
  WHERE s.warehouse_id=p_warehouse_id AND s.product_id=line.product_id FOR UPDATE;
  IF NOT FOUND OR available<line.quantity THEN
   RAISE EXCEPTION 'رصيد «%» غير كافٍ. المتاح % %.',item_name,COALESCE(available,0),item_unit USING ERRCODE='22023';
  END IF;
 END LOOP;

 FOR line IN
  SELECT (value->>'product_id')::uuid AS product_id,(value->>'quantity')::numeric AS quantity,ord
  FROM jsonb_array_elements(p_items) WITH ORDINALITY AS i(value,ord) ORDER BY ord
 LOOP
  SELECT p.name,p.unit INTO item_name,item_unit FROM public.products p WHERE p.id=line.product_id;
  DECLARE issue_id uuid:=gen_random_uuid();
  BEGIN
   issued:=inventory_private.issue_to_recipient(issue_id,p_warehouse_id,line.product_id,line.quantity,p_department_id,p_recipient_id,p_reason,batch_note);
   SELECT i.unit_price_snapshot INTO price FROM public.stock_issues i WHERE i.id=issue_id;
   lines:=lines||jsonb_build_array(jsonb_build_object('id',issue_id,'product_name',item_name,
     'unit',item_unit,'quantity',line.quantity,'unit_price',price,'remaining',issued->'remaining'));
  END;
 END LOOP;
 answer:=jsonb_build_object('success',true,'batch_id',p_request_id,'department',department,'recipient_name',recipient,
                            'created_at',clock_timestamp(),'reason',p_reason,'note',p_note,'lines',lines);
 INSERT INTO inventory_private.issue_batches_v1(id,actor_id,payload,result) VALUES(p_request_id,actor,payload,answer);
 RETURN answer||jsonb_build_object('replayed',false);
END $$;

CREATE FUNCTION inventory_private.read_issue_batch_v1(p_batch_id uuid,p_issue_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE summary jsonb; lines jsonb;
BEGIN
 IF auth.uid() IS NULL OR NOT COALESCE(inventory_private.active_role() IN ('admin','warehouse','viewer'),false) THEN
  RAISE EXCEPTION 'ليس لديك صلاحية قراءة سجل الصرف' USING ERRCODE='42501';
 END IF;
 SELECT b.result INTO summary FROM inventory_private.issue_batches_v1 b WHERE b.id=p_batch_id
 AND EXISTS(SELECT 1 FROM jsonb_array_elements(b.result->'lines') AS line(item) WHERE item->>'id'=p_issue_id::text);
 IF NOT FOUND THEN RAISE EXCEPTION 'سند الصرف غير موجود' USING ERRCODE='22023'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.stock_issues WHERE id=p_issue_id) THEN
  RAISE EXCEPTION 'حركة الصرف غير موجودة في السجل' USING ERRCODE='22023';
 END IF;
 SELECT jsonb_agg(line.item||jsonb_build_object('quantity',i.quantity,'unit_price',i.unit_price_snapshot) ORDER BY line.ord)
 INTO lines FROM jsonb_array_elements(summary->'lines') WITH ORDINALITY AS line(item,ord)
 JOIN public.stock_issues i ON i.id=(line.item->>'id')::uuid;
 RETURN summary||jsonb_build_object('lines',COALESCE(lines,'[]'));
END $$;

CREATE FUNCTION public.save_issue_batch_v1(p_request_id uuid,p_warehouse_id uuid,p_department_id uuid,p_recipient_id uuid,
 p_items jsonb,p_reason text,p_note text)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$
 SELECT inventory_private.save_issue_batch_v1(p_request_id,p_warehouse_id,p_department_id,p_recipient_id,p_items,p_reason,p_note)
$$;
CREATE FUNCTION public.read_issue_batch_v1(p_batch_id uuid,p_issue_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
 SELECT inventory_private.read_issue_batch_v1(p_batch_id,p_issue_id)
$$;
REVOKE ALL ON FUNCTION public.save_issue_batch_v1(uuid,uuid,uuid,uuid,jsonb,text,text),
 public.read_issue_batch_v1(uuid,uuid),inventory_private.save_issue_batch_v1(uuid,uuid,uuid,uuid,jsonb,text,text),
 inventory_private.read_issue_batch_v1(uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.save_issue_batch_v1(uuid,uuid,uuid,uuid,jsonb,text,text),
 public.read_issue_batch_v1(uuid,uuid),inventory_private.save_issue_batch_v1(uuid,uuid,uuid,uuid,jsonb,text,text),
 inventory_private.read_issue_batch_v1(uuid,uuid) TO authenticated;
NOTIFY pgrst,'reload schema';
