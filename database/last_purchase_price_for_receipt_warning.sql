CREATE INDEX IF NOT EXISTS stock_receipts_product_date_idx
 ON public.stock_receipts(product_id,created_at DESC,id DESC);

CREATE FUNCTION public.last_purchase_price_v1(p_product_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE answer jsonb;
BEGIN
 IF auth.uid() IS NULL OR NOT COALESCE(public.current_user_role() IN ('admin','warehouse'),false) THEN
  RAISE EXCEPTION 'قراءة سعر الشراء متاحة للمدير وأمين المخزن' USING ERRCODE='42501';
 END IF;
 SELECT jsonb_build_object(
   'base_unit',CASE WHEN r.stock_quantity_factor IS NOT NULL AND r.unit_snapshot='كرتون' THEN 'حبة'
                    WHEN r.stock_quantity_factor IS NOT NULL AND r.unit_snapshot='كيس' THEN 'كيلو'
                    ELSE COALESCE(r.unit_snapshot,p.unit) END,
   'base_price',r.unit_price_snapshot/COALESCE(r.stock_quantity_factor,1),
   'package_type',COALESCE(r.package_receipt->>'type',
     CASE WHEN r.stock_quantity_factor IS NOT NULL AND r.unit_snapshot IN ('كرتون','كيس') THEN r.unit_snapshot END),
   'package_size',COALESCE((r.package_receipt->>'size')::numeric,
     CASE WHEN r.unit_snapshot IN ('كرتون','كيس') THEN r.stock_quantity_factor END),
   'package_price',COALESCE((r.package_receipt->>'price')::numeric,
     CASE WHEN r.stock_quantity_factor IS NOT NULL AND r.unit_snapshot IN ('كرتون','كيس') THEN r.unit_price_snapshot END),
   'created_at',r.created_at
 ) INTO answer
 FROM public.stock_receipts r JOIN public.products p ON p.id=r.product_id
 WHERE r.product_id=p_product_id AND r.quantity>0 AND r.unit_price_snapshot IS NOT NULL
   AND (r.stock_quantity_factor IS NULL OR r.stock_quantity_factor>0)
   AND (r.request_payload->>'kind') IS DISTINCT FROM 'product_edit'
   AND (r.request_payload->>'barcode' IS NOT NULL
     OR (r.request_payload IS NULL AND btrim(COALESCE(r.note,'')) !~
          '^(تسوية (جلسة )?جرد|جلسة جرد|الجرد الفعلي|جرد فعلي|إضافة كمية من تعديل الصنف)($|[ :])'))
 ORDER BY r.created_at DESC,r.id DESC LIMIT 1;
 RETURN answer;
END $$;
REVOKE ALL ON FUNCTION public.last_purchase_price_v1(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.last_purchase_price_v1(uuid) TO authenticated;
NOTIFY pgrst,'reload schema';
