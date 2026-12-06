CREATE TABLE inventory_private.count_sessions_v1(
 id uuid PRIMARY KEY,warehouse_id uuid NOT NULL,warehouse_name text NOT NULL,
 created_by uuid NOT NULL,created_by_name text NOT NULL,created_at timestamptz NOT NULL DEFAULT now(),
 status text NOT NULL DEFAULT 'draft' CHECK(status IN ('draft','approved','cancelled')),
 revision integer NOT NULL DEFAULT 1,items jsonb NOT NULL,
 approved_by uuid,approved_by_name text,approved_at timestamptz
);
ALTER TABLE inventory_private.count_sessions_v1 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON inventory_private.count_sessions_v1 FROM PUBLIC,anon,authenticated;

CREATE FUNCTION inventory_private.count_stock_token_v1(p_warehouse uuid,p_product uuid) RETURNS text
LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
 SELECT md5(to_jsonb(s)::text||s.xmin::text) FROM public.stock s WHERE warehouse_id=p_warehouse AND product_id=p_product
$$;
REVOKE ALL ON FUNCTION inventory_private.count_stock_token_v1(uuid,uuid) FROM PUBLIC,anon,authenticated;

CREATE FUNCTION inventory_private.inventory_count_v1(p_action text,p_session_id uuid DEFAULT NULL,p_warehouse_id uuid DEFAULT NULL,p_items jsonb DEFAULT NULL,p_revision integer DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' SET lock_timeout='5s' AS $$
DECLARE role_name text:=inventory_private.active_role(); doc inventory_private.count_sessions_v1%ROWTYPE;
 item jsonb; entry jsonb; v_items jsonb; result jsonb; wh text; i integer; actual numeric; current_token text; pid uuid; old_qty numeric; diff numeric;
BEGIN
 IF auth.uid() IS NULL OR COALESCE(role_name IN ('admin','warehouse'),false)=false THEN RAISE EXCEPTION 'الجرد متاح للمدير وأمين المخزن فقط' USING ERRCODE='42501'; END IF;
 IF p_action='warehouses' THEN
 SELECT COALESCE(jsonb_agg(jsonb_build_object('id',id,'name',name) ORDER BY name),'[]') INTO result FROM public.warehouses; RETURN result; END IF;
 IF p_action='list' THEN
 SELECT COALESCE(jsonb_agg(to_jsonb(x) ORDER BY created_at DESC),'[]') INTO result FROM
 (SELECT id,warehouse_name,status,revision,created_at,created_by,approved_at,approved_by FROM inventory_private.count_sessions_v1 WHERE role_name='admin' OR created_by=auth.uid() ORDER BY created_at DESC LIMIT 50)x;
 RETURN result;
 END IF;
 IF p_session_id IS NULL THEN RAISE EXCEPTION 'رقم جلسة الجرد مطلوب' USING ERRCODE='22023'; END IF;
 IF p_action='create' THEN
  PERFORM pg_advisory_xact_lock(hashtextextended(p_session_id::text,2));
  SELECT * INTO doc FROM inventory_private.count_sessions_v1 WHERE id=p_session_id;
  IF FOUND THEN
    IF doc.created_by<>auth.uid() OR doc.warehouse_id IS DISTINCT FROM p_warehouse_id THEN RAISE EXCEPTION 'رقم الجلسة مستخدم' USING ERRCODE='22023'; END IF;
    RETURN to_jsonb(doc);
  END IF;
  SELECT name INTO wh FROM public.warehouses WHERE id=p_warehouse_id;
  IF wh IS NULL THEN RAISE EXCEPTION 'حدد مخزنًا صالحًا' USING ERRCODE='22023'; END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_object('product_id',p.id,'name',p.name,'barcode',p.barcode,'unit',p.unit,'price',p.unit_price,
   'system_qty',COALESCE(s.quantity,0),'stock_token',CASE WHEN s.id IS NULL THEN NULL ELSE md5(to_jsonb(s)::text||s.xmin::text) END,'actual',NULL) ORDER BY p.name,p.id),'[]') INTO v_items
  FROM public.products p LEFT JOIN public.stock s ON s.product_id=p.id AND s.warehouse_id=p_warehouse_id WHERE p.active;
  IF jsonb_array_length(v_items)=0 THEN RAISE EXCEPTION 'لا توجد أصناف فعالة للجرد' USING ERRCODE='22023'; END IF;
  INSERT INTO inventory_private.count_sessions_v1(id,warehouse_id,warehouse_name,created_by,created_by_name,items) VALUES(p_session_id,p_warehouse_id,wh,auth.uid(),COALESCE(NULLIF((SELECT full_name FROM public.user_roles WHERE user_id=auth.uid()),''),'موظف'),v_items) RETURNING * INTO doc;
  RETURN to_jsonb(doc);
 END IF;
 SELECT * INTO doc FROM inventory_private.count_sessions_v1 WHERE id=p_session_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'جلسة الجرد غير موجودة' USING ERRCODE='22023'; END IF;
 IF role_name<>'admin' AND doc.created_by<>auth.uid() THEN RAISE EXCEPTION 'لا يمكنك الوصول لجرد مستخدم آخر' USING ERRCODE='42501'; END IF;
 IF p_action='get' THEN RETURN to_jsonb(doc); END IF;
 IF p_action='approve' AND role_name<>'admin' THEN RAISE EXCEPTION 'اعتماد الجرد متاح للمدير فقط' USING ERRCODE='42501'; END IF;
 IF p_action='approve' AND doc.status='approved' THEN RETURN to_jsonb(doc); END IF;
 IF doc.status<>'draft' THEN RAISE EXCEPTION 'الجلسة مغلقة' USING ERRCODE='22023'; END IF;
 IF p_revision IS DISTINCT FROM doc.revision THEN RAISE EXCEPTION 'تغيرت المسودة في جهاز آخر. أعد فتحها قبل الحفظ' USING ERRCODE='40001'; END IF;
 IF p_action='save' THEN
  IF jsonb_typeof(p_items) IS DISTINCT FROM 'array' OR jsonb_array_length(p_items)<>jsonb_array_length(doc.items) THEN RAISE EXCEPTION 'قائمة الجرد غير مكتملة' USING ERRCODE='22023'; END IF;
  v_items:=doc.items;
  FOR i IN 0..jsonb_array_length(v_items)-1 LOOP
   entry:=p_items->i;
   IF entry->>'product_id' IS DISTINCT FROM v_items->i->>'product_id' THEN RAISE EXCEPTION 'الأصناف غير مطابقة' USING ERRCODE='22023'; END IF;
   IF entry->'actual' IS NULL OR entry->'actual'='null'::jsonb THEN actual:=NULL;
   ELSE
    IF jsonb_typeof(entry->'actual')<>'number' THEN RAISE EXCEPTION 'الكمية يجب أن تكون رقمًا' USING ERRCODE='22023'; END IF;
    actual:=(entry->>'actual')::numeric;
    IF actual<0 OR actual::text IN ('NaN','Infinity','-Infinity') THEN RAISE EXCEPTION 'الكمية غير صالحة' USING ERRCODE='22023'; END IF;
   END IF;
   v_items:=jsonb_set(v_items,ARRAY[i::text,'actual'],COALESCE(to_jsonb(actual),'null'::jsonb));
  END LOOP;
  UPDATE inventory_private.count_sessions_v1 SET items=v_items,revision=revision+1 WHERE id=doc.id RETURNING * INTO doc;
 ELSIF p_action='cancel' THEN
  UPDATE inventory_private.count_sessions_v1 SET status='cancelled',revision=revision+1 WHERE id=doc.id RETURNING * INTO doc;
 ELSIF p_action='approve' THEN
  -- Same product->stock lock order as receipt/restore, before comparing any captured state.
  LOCK TABLE public.products,public.stock IN SHARE ROW EXCLUSIVE MODE;
  IF NOT EXISTS(SELECT 1 FROM public.warehouses WHERE id=doc.warehouse_id) THEN RAISE EXCEPTION 'المخزن لم يعد موجودًا' USING ERRCODE='40001'; END IF;
  FOR item IN SELECT value FROM jsonb_array_elements(doc.items) LOOP
   IF item->'actual'='null'::jsonb THEN RAISE EXCEPTION 'أكمل جميع الكميات أو ألغِ الجلسة' USING ERRCODE='22023'; END IF;
   pid:=(item->>'product_id')::uuid;
   SELECT inventory_private.count_stock_token_v1(doc.warehouse_id,pid) INTO current_token;
   IF current_token IS DISTINCT FROM item->>'stock_token' OR NOT EXISTS(SELECT 1 FROM public.products WHERE id=pid AND active AND name=item->>'name' AND unit=item->>'unit' AND unit_price=(item->>'price')::numeric) THEN
    RAISE EXCEPTION 'تغير الصنف أو مخزونه أثناء الجرد: %. ابدأ جلسة جديدة وأعد العد',item->>'name' USING ERRCODE='40001'; END IF;
  END LOOP;
  FOR item IN SELECT value FROM jsonb_array_elements(doc.items) LOOP
   pid:=(item->>'product_id')::uuid;actual:=(item->>'actual')::numeric;old_qty:=(item->>'system_qty')::numeric;diff:=actual-old_qty;
   IF diff<>0 THEN
    INSERT INTO public.stock(warehouse_id,product_id,quantity) VALUES(doc.warehouse_id,pid,actual)
     ON CONFLICT(warehouse_id,product_id) DO UPDATE SET quantity=EXCLUDED.quantity,updated_at=clock_timestamp();
    IF diff>0 THEN
     INSERT INTO public.stock_receipts(warehouse_id,product_id,quantity,received_by,note,unit_price_snapshot) VALUES(doc.warehouse_id,pid,diff,auth.uid(),'تسوية جلسة جرد '||doc.id,(item->>'price')::numeric);
    ELSE
     INSERT INTO public.stock_issues(warehouse_id,product_id,quantity,issued_by,received_by_name,reason,note,unit_price_snapshot) VALUES(doc.warehouse_id,pid,-diff,auth.uid(),'جرد فعلي','تسوية جرد','جلسة جرد '||doc.id,(item->>'price')::numeric);
    END IF;
   END IF;
  END LOOP;
  UPDATE inventory_private.count_sessions_v1 SET status='approved',approved_by=auth.uid(),approved_by_name=COALESCE(NULLIF((SELECT full_name FROM public.user_roles WHERE user_id=auth.uid()),''),'مدير'),approved_at=clock_timestamp(),revision=revision+1 WHERE id=doc.id RETURNING * INTO doc;
 ELSE RAISE EXCEPTION 'إجراء غير معروف' USING ERRCODE='22023';
 END IF;
 RETURN to_jsonb(doc);
END $$;
CREATE FUNCTION public.inventory_count_v1(p_action text,p_session_id uuid DEFAULT NULL,p_warehouse_id uuid DEFAULT NULL,p_items jsonb DEFAULT NULL,p_revision integer DEFAULT NULL) RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT inventory_private.inventory_count_v1(p_action,p_session_id,p_warehouse_id,p_items,p_revision) $$;
REVOKE ALL ON FUNCTION inventory_private.inventory_count_v1(text,uuid,uuid,jsonb,integer),public.inventory_count_v1(text,uuid,uuid,jsonb,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION inventory_private.inventory_count_v1(text,uuid,uuid,jsonb,integer),public.inventory_count_v1(text,uuid,uuid,jsonb,integer) TO authenticated;
NOTIFY pgrst,'reload schema';
