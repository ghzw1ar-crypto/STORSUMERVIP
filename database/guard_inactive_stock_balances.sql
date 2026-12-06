CREATE FUNCTION inventory_private.guard_product_deactivation()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $$
BEGIN
 IF EXISTS(SELECT 1 FROM public.stock WHERE product_id=NEW.id AND quantity<>0) THEN
  RAISE EXCEPTION 'لا يمكن تعطيل صنف عليه رصيد في أحد المخازن. سوِّ الرصيد بحركة موثّقة أولًا.'
   USING ERRCODE='23514';
 END IF;
 RETURN NEW;
END
$$;

CREATE TRIGGER guard_product_deactivation
BEFORE UPDATE OF active ON public.products
FOR EACH ROW WHEN (OLD.active IS DISTINCT FROM NEW.active AND NEW.active IS FALSE)
EXECUTE FUNCTION inventory_private.guard_product_deactivation();

CREATE FUNCTION inventory_private.guard_new_balance_on_inactive_product()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $$
DECLARE product_active boolean;
BEGIN
 IF NEW.quantity=0 THEN RETURN NEW; END IF;
 IF TG_OP='UPDATE' THEN
  IF OLD.product_id=NEW.product_id AND OLD.warehouse_id=NEW.warehouse_id AND OLD.quantity<>0 THEN
   RETURN NEW;
  END IF;
 END IF;
 -- A new nonzero balance and deactivation serialize on the same product row.
 SELECT active INTO product_active FROM public.products WHERE id=NEW.product_id FOR SHARE;
 IF product_active IS FALSE THEN
  RAISE EXCEPTION 'الصنف معطّل. فعّله قبل إنشاء رصيد جديد.' USING ERRCODE='23514';
 END IF;
 RETURN NEW;
END
$$;

CREATE TRIGGER guard_new_balance_on_inactive_product
BEFORE INSERT OR UPDATE OF quantity,product_id,warehouse_id ON public.stock
FOR EACH ROW EXECUTE FUNCTION inventory_private.guard_new_balance_on_inactive_product();

REVOKE ALL ON FUNCTION inventory_private.guard_product_deactivation(),
 inventory_private.guard_new_balance_on_inactive_product() FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION inventory_private.inventory_count_v1(p_action text, p_session_id uuid DEFAULT NULL::uuid, p_warehouse_id uuid DEFAULT NULL::uuid, p_items jsonb DEFAULT NULL::jsonb, p_revision integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET lock_timeout TO '5s'
AS $function$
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
  SELECT COALESCE(jsonb_agg(jsonb_build_object('product_id',p.id,'name',p.name,'barcode',p.barcode,'unit',p.unit,'price',p.unit_price,'active',p.active,
   'system_qty',COALESCE(s.quantity,0),'stock_token',CASE WHEN s.id IS NULL THEN NULL ELSE md5(to_jsonb(s)::text||s.xmin::text) END,'actual',NULL) ORDER BY p.name,p.id),'[]') INTO v_items
  FROM public.products p LEFT JOIN public.stock s ON s.product_id=p.id AND s.warehouse_id=p_warehouse_id WHERE p.active OR COALESCE(s.quantity,0)<>0;
  IF jsonb_array_length(v_items)=0 THEN RAISE EXCEPTION 'لا توجد أصناف للجرد' USING ERRCODE='22023'; END IF;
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
  IF EXISTS(
   SELECT 1 FROM public.stock s JOIN public.products p ON p.id=s.product_id
   WHERE s.warehouse_id=doc.warehouse_id AND s.quantity<>0 AND NOT p.active
     AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(doc.items) AS counted(item)
                    WHERE counted.item->>'product_id'=p.id::text)
  ) THEN
   RAISE EXCEPTION 'توجد أصناف معطّلة تحمل رصيدًا ولم تُدرج في المسودة. ابدأ جلسة جرد جديدة' USING ERRCODE='40001';
  END IF;
  FOR item IN SELECT value FROM jsonb_array_elements(doc.items) LOOP
   IF item->'actual'='null'::jsonb THEN RAISE EXCEPTION 'أكمل جميع الكميات أو ألغِ الجلسة' USING ERRCODE='22023'; END IF;
   pid:=(item->>'product_id')::uuid;
   SELECT inventory_private.count_stock_token_v1(doc.warehouse_id,pid) INTO current_token;
   IF current_token IS DISTINCT FROM item->>'stock_token' OR NOT EXISTS(SELECT 1 FROM public.products WHERE id=pid AND active=COALESCE((item->>'active')::boolean,true) AND name=item->>'name' AND unit=item->>'unit' AND unit_price=(item->>'price')::numeric) THEN
    RAISE EXCEPTION 'تغير الصنف أو مخزونه أثناء الجرد: %. ابدأ جلسة جديدة وأعد العد',item->>'name' USING ERRCODE='40001'; END IF;
  END LOOP;
  FOR item IN SELECT value FROM jsonb_array_elements(doc.items) LOOP
   pid:=(item->>'product_id')::uuid;actual:=(item->>'actual')::numeric;old_qty:=(item->>'system_qty')::numeric;diff:=actual-old_qty;
   IF diff<>0 THEN
    IF (item->>'active')::boolean IS FALSE THEN
     UPDATE public.stock SET quantity=actual,updated_at=clock_timestamp()
     WHERE warehouse_id=doc.warehouse_id AND product_id=pid;
    ELSE
     INSERT INTO public.stock(warehouse_id,product_id,quantity) VALUES(doc.warehouse_id,pid,actual)
      ON CONFLICT(warehouse_id,product_id) DO UPDATE SET quantity=EXCLUDED.quantity,updated_at=clock_timestamp();
    END IF;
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
END $function$;
