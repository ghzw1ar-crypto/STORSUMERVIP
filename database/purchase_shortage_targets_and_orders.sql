CREATE TABLE inventory_private.purchase_targets_v1 (
 warehouse_id uuid NOT NULL,
 product_id uuid NOT NULL,
 target_quantity numeric NOT NULL CHECK (target_quantity>0 AND target_quantity<=1000000000),
 unit text NOT NULL,
 updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 updated_by uuid NOT NULL,
 PRIMARY KEY (warehouse_id,product_id)
);

CREATE TABLE inventory_private.purchase_orders_v1 (
 id uuid PRIMARY KEY,
 warehouse_id uuid NOT NULL,
 product_id uuid NOT NULL,
 product_name text NOT NULL,
 quantity numeric NOT NULL CHECK (quantity>0),
 unit text NOT NULL,
 base_quantity numeric NOT NULL CHECK (base_quantity>0),
 base_unit text NOT NULL,
 target_quantity numeric NOT NULL,
 starting_balance numeric NOT NULL,
 quote_token text NOT NULL,
 status text NOT NULL DEFAULT 'ordered' CHECK (status IN ('ordered','received','cancelled')),
 ordered_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 ordered_by uuid NOT NULL,
 closed_at timestamptz,
 closed_by uuid
);
CREATE UNIQUE INDEX purchase_one_open_order_v1
 ON inventory_private.purchase_orders_v1(warehouse_id,product_id) WHERE status='ordered';
ALTER TABLE inventory_private.purchase_targets_v1 ENABLE ROW LEVEL SECURITY;
ALTER TABLE inventory_private.purchase_orders_v1 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE inventory_private.purchase_targets_v1,inventory_private.purchase_orders_v1 FROM PUBLIC,anon,authenticated;

CREATE FUNCTION inventory_private.purchase_quote_v1(item public.products,balance numeric,target numeric)
RETURNS jsonb LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 SELECT CASE WHEN target>balance THEN
  jsonb_build_object(
   'quantity',CASE WHEN item.package_type IS NOT NULL THEN ceil((target-balance)/item.package_size)
                   WHEN item.unit IN ('حبة','كرتون','كيس','علبة','صندوق') THEN ceil(target-balance)
                   ELSE target-balance END,
   'unit',COALESCE(item.package_type,item.unit),
   'base_quantity',CASE WHEN item.package_type IS NOT NULL THEN ceil((target-balance)/item.package_size)*item.package_size
                        WHEN item.unit IN ('حبة','كرتون','كيس','علبة','صندوق') THEN ceil(target-balance)
                        ELSE target-balance END,
   'base_unit',item.unit,
   'token',md5(jsonb_build_array(item.id,item.unit,item.min_stock,item.package_type,item.package_size,balance,target)::text))
  ELSE NULL END
$$;
REVOKE ALL ON FUNCTION inventory_private.purchase_quote_v1(public.products,numeric,numeric) FROM PUBLIC,anon,authenticated;

CREATE FUNCTION inventory_private.purchase_list_v1(
 p_action text,p_warehouse_id uuid DEFAULT NULL,p_product_id uuid DEFAULT NULL,
 p_target numeric DEFAULT NULL,p_unit text DEFAULT NULL,p_token text DEFAULT NULL,p_order_id uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' SET lock_timeout='5s' AS $$
DECLARE actor uuid:=auth.uid(); actor_role text:=inventory_private.active_role();
 item public.products%ROWTYPE; previous inventory_private.purchase_orders_v1%ROWTYPE;
 balance numeric; target numeric; quote jsonb; result jsonb;
BEGIN
 IF actor IS NULL OR NOT COALESCE(actor_role IN ('admin','warehouse','viewer'),false) THEN
  RAISE EXCEPTION 'لا تملك صلاحية فتح قائمة الشراء' USING ERRCODE='42501';
 END IF;
 IF p_action='warehouses' THEN
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id',w.id,'name',w.name) ORDER BY w.name,w.id),'[]') INTO result FROM public.warehouses w;
  RETURN jsonb_build_object('role',actor_role,'warehouses',result);
 END IF;
 IF p_warehouse_id IS NULL OR NOT EXISTS(SELECT 1 FROM public.warehouses WHERE id=p_warehouse_id) THEN
  RAISE EXCEPTION 'اختر مخزنًا صالحًا' USING ERRCODE='22023';
 END IF;
 IF p_action='list' THEN
  SELECT jsonb_build_object(
   'role',actor_role,
   'items',(
     SELECT COALESCE(jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'barcode',p.barcode,'unit',p.unit,
       'balance',COALESCE(s.quantity,0),'minimum',p.min_stock,'target',t.target_quantity,
       'quote',inventory_private.purchase_quote_v1(p,COALESCE(s.quantity,0),t.target_quantity))
       ORDER BY p.name,p.id),'[]')
     FROM public.products p
     LEFT JOIN public.stock s ON s.product_id=p.id AND s.warehouse_id=p_warehouse_id
     LEFT JOIN inventory_private.purchase_targets_v1 t ON t.product_id=p.id AND t.warehouse_id=p_warehouse_id AND t.unit=p.unit
     WHERE p.active),
   'orders',(
     SELECT COALESCE(jsonb_agg(jsonb_build_object('id',o.id,'product_id',o.product_id,'name',o.product_name,
       'quantity',o.quantity,'unit',o.unit,'base_quantity',o.base_quantity,'base_unit',o.base_unit,'ordered_at',o.ordered_at)
       ORDER BY o.ordered_at DESC,o.id),'[]')
     FROM inventory_private.purchase_orders_v1 o WHERE o.warehouse_id=p_warehouse_id AND o.status='ordered'))
  INTO result;
  RETURN result;
 END IF;
 IF actor_role='viewer' THEN RAISE EXCEPTION 'تعديل قائمة الشراء متاح للمدير وأمين المخزن' USING ERRCODE='42501'; END IF;

 IF p_action IN ('received','cancelled') THEN
  SELECT * INTO previous FROM inventory_private.purchase_orders_v1 WHERE id=p_order_id AND warehouse_id=p_warehouse_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'الطلب غير موجود في هذا المخزن' USING ERRCODE='22023'; END IF;
  IF previous.status=p_action THEN RETURN jsonb_build_object('success',true,'replayed',true); END IF;
  IF previous.status<>'ordered' THEN RAISE EXCEPTION 'أُغلق هذا الطلب مسبقًا. حدّث القائمة.' USING ERRCODE='40001'; END IF;
  UPDATE inventory_private.purchase_orders_v1 SET status=p_action,closed_at=clock_timestamp(),closed_by=actor WHERE id=previous.id;
  RETURN jsonb_build_object('success',true);
 END IF;
 IF p_action NOT IN ('target','order') OR p_action IS NULL OR p_product_id IS NULL THEN
  RAISE EXCEPTION 'الطلب أو الصنف غير صالح' USING ERRCODE='22023';
 END IF;

 PERFORM pg_advisory_xact_lock(hashtextextended(p_warehouse_id::text||':'||p_product_id::text,29));
 IF p_action='order' THEN
  IF p_order_id IS NULL OR p_token IS NULL THEN
   RAISE EXCEPTION 'حدّث كمية الشراء قبل تسجيل الطلب' USING ERRCODE='22023';
  END IF;
  SELECT * INTO previous FROM inventory_private.purchase_orders_v1 WHERE id=p_order_id;
  IF FOUND THEN
   IF previous.product_id IS DISTINCT FROM p_product_id OR previous.warehouse_id IS DISTINCT FROM p_warehouse_id
      OR previous.quote_token IS DISTINCT FROM p_token OR previous.ordered_by IS DISTINCT FROM actor THEN
    RAISE EXCEPTION 'رقم الطلب مستخدم لعملية أخرى' USING ERRCODE='22023';
   END IF;
   RETURN jsonb_build_object('success',true,'order_id',previous.id,'replayed',true);
  END IF;
  SELECT * INTO previous FROM inventory_private.purchase_orders_v1
   WHERE warehouse_id=p_warehouse_id AND product_id=p_product_id AND status='ordered';
  IF FOUND THEN RETURN jsonb_build_object('success',true,'already_ordered',true,'order_id',previous.id); END IF;
 END IF;
 SELECT * INTO item FROM public.products WHERE id=p_product_id AND active FOR SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION 'الصنف غير متاح' USING ERRCODE='22023'; END IF;
 IF p_action='target' THEN
  IF p_unit IS DISTINCT FROM item.unit THEN RAISE EXCEPTION 'تغيّرت وحدة الصنف. حدّث القائمة.' USING ERRCODE='40001'; END IF;
  IF p_target IS NULL OR p_target<=GREATEST(item.min_stock,0) OR p_target>1000000000
    OR (item.unit IN ('حبة','كرتون','كيس','علبة','صندوق') AND p_target<>trunc(p_target)) THEN
   RAISE EXCEPTION 'أدخل هدفًا أعلى من الحد الأدنى وبوحدة الصنف' USING ERRCODE='22023';
  END IF;
  INSERT INTO inventory_private.purchase_targets_v1(warehouse_id,product_id,target_quantity,unit,updated_by)
   VALUES(p_warehouse_id,p_product_id,p_target,item.unit,actor)
   ON CONFLICT(warehouse_id,product_id) DO UPDATE SET target_quantity=EXCLUDED.target_quantity,unit=EXCLUDED.unit,
    updated_by=EXCLUDED.updated_by,updated_at=clock_timestamp();
  RETURN jsonb_build_object('success',true);
 END IF;

 SELECT s.quantity INTO balance FROM public.stock s WHERE s.warehouse_id=p_warehouse_id AND s.product_id=p_product_id FOR SHARE;
 balance:=COALESCE(balance,0);
 SELECT t.target_quantity INTO target FROM inventory_private.purchase_targets_v1 t
  WHERE t.warehouse_id=p_warehouse_id AND t.product_id=p_product_id AND t.unit=item.unit;
 quote:=inventory_private.purchase_quote_v1(item,balance,target);
 IF balance>item.min_stock OR quote IS NULL OR p_token IS DISTINCT FROM (quote->>'token') THEN
  RAISE EXCEPTION 'تغيّر الرصيد أو الهدف. راجع كمية الشراء الجديدة' USING ERRCODE='40001';
 END IF;
 INSERT INTO inventory_private.purchase_orders_v1(
  id,warehouse_id,product_id,product_name,quantity,unit,base_quantity,base_unit,target_quantity,starting_balance,quote_token,ordered_by
 ) VALUES(p_order_id,p_warehouse_id,p_product_id,item.name,(quote->>'quantity')::numeric,quote->>'unit',
  (quote->>'base_quantity')::numeric,quote->>'base_unit',target,balance,p_token,actor);
 RETURN jsonb_build_object('success',true,'order_id',p_order_id);
END $$;

CREATE FUNCTION public.purchase_list_v1(
 p_action text,p_warehouse_id uuid DEFAULT NULL,p_product_id uuid DEFAULT NULL,
 p_target numeric DEFAULT NULL,p_unit text DEFAULT NULL,p_token text DEFAULT NULL,p_order_id uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$
 SELECT inventory_private.purchase_list_v1(p_action,p_warehouse_id,p_product_id,p_target,p_unit,p_token,p_order_id)
$$;
REVOKE ALL ON FUNCTION public.purchase_list_v1(text,uuid,uuid,numeric,text,text,uuid),
 inventory_private.purchase_list_v1(text,uuid,uuid,numeric,text,text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.purchase_list_v1(text,uuid,uuid,numeric,text,text,uuid),
 inventory_private.purchase_list_v1(text,uuid,uuid,numeric,text,text,uuid) TO authenticated;
NOTIFY pgrst,'reload schema';
