CREATE INDEX IF NOT EXISTS stock_issues_operations_date_idx ON public.stock_issues(created_at DESC,id DESC);
CREATE INDEX IF NOT EXISTS stock_receipts_operations_date_idx ON public.stock_receipts(created_at DESC,id DESC);

CREATE FUNCTION public.search_inventory_operations(
 p_from timestamptz,p_until timestamptz,p_query text DEFAULT '',p_kind text DEFAULT '',
 p_before_at timestamptz DEFAULT NULL,p_before_id uuid DEFAULT NULL,p_before_table text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE
 actor_role text := public.current_user_role();
 result jsonb;
BEGIN
 IF NOT COALESCE(actor_role IN ('admin','warehouse','viewer'),false) THEN
   RAISE EXCEPTION 'الحساب لا يملك صلاحية قراءة العمليات' USING ERRCODE='42501';
 END IF;
 IF p_from IS NULL OR p_until IS NULL OR p_from>=p_until OR length(COALESCE(p_query,''))>160
    OR p_kind IS NULL OR p_kind NOT IN ('','issue','receipt','adjustment')
    OR (p_before_at IS NOT NULL AND (p_before_id IS NULL OR p_before_table IS NULL OR p_before_table NOT IN ('stock_issues','stock_receipts'))) THEN
   RAISE EXCEPTION 'تحقق من تواريخ البحث ونوع العملية' USING ERRCODE='22023';
 END IF;

 WITH terms AS (
   SELECT term FROM regexp_split_to_table(
     lower(translate(btrim(COALESCE(p_query,'')),'٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹','01234567890123456789')),
     '[[:space:]]+'
   ) AS t(term) WHERE term<>''
 ), ledger AS (
   SELECT i.id,i.created_at,i.product_id,i.quantity,i.unit_price_snapshot,i.note,
          i.received_by_name,i.department_name,i.reason,'stock_issues' AS table_name,'issue' AS movement_type
   FROM public.stock_issues i WHERE i.created_at>=p_from AND i.created_at<p_until AND p_kind<>'receipt'
   UNION ALL
   SELECT r.id,r.created_at,r.product_id,r.quantity,r.unit_price_snapshot,r.note,
          NULL::text,NULL::text,NULL::text,'stock_receipts','receipt'
   FROM public.stock_receipts r WHERE r.created_at>=p_from AND r.created_at<p_until AND p_kind<>'issue'
 ), matching AS NOT MATERIALIZED (
   SELECT l.id,l.created_at,l.quantity,l.unit_price_snapshot,l.note,l.received_by_name,l.department_name,l.reason,
          l.table_name AS "table",l.movement_type,k.kind,
          jsonb_build_object('name',p.name,'barcode',p.barcode,'unit',p.unit) AS product
   FROM ledger l
   LEFT JOIN public.products p ON p.id=l.product_id
   CROSS JOIN LATERAL (
     SELECT CASE WHEN COALESCE(l.department_name,'')='' AND (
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
         'receipt',count(*) FILTER(WHERE kind='receipt'),'adjustment',count(*) FILTER(WHERE kind='adjustment')) FROM matching
   ) ELSE NULL END
 ) INTO result;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.search_inventory_operations(timestamptz,timestamptz,text,text,timestamptz,uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.search_inventory_operations(timestamptz,timestamptz,text,text,timestamptz,uuid,text) TO authenticated;
NOTIFY pgrst,'reload schema';
