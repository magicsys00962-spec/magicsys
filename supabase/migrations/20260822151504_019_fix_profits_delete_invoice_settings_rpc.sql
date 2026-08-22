-- ============================================
-- 1. Fix get_profits_report: subtract return costs from total cost
-- ============================================
CREATE OR REPLACE FUNCTION public.get_profits_report(
  p_user_id UUID,
  p_start_date DATE,
  p_end_date DATE
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user RECORD;
  v_invoices JSONB;
  v_top_products JSONB;
  v_total_revenue DECIMAL(15,3) := 0;
  v_total_cost DECIMAL(15,3) := 0;
  v_total_profit DECIMAL(15,3) := 0;
  v_total_returns DECIMAL(15,3) := 0;
  v_total_return_cost DECIMAL(15,3) := 0;
BEGIN
  SELECT * INTO v_user FROM users WHERE id = p_user_id AND is_active = true;
  IF NOT FOUND THEN RETURN jsonb_build_object('success', false, 'message', 'المستخدم غير موجود'); END IF;

  IF v_user.role != 'ADMIN' THEN
    IF NOT (
      COALESCE((v_user.permissions->>'reports_profits')::boolean, false) OR
      COALESCE((v_user.permissions->>'reports')::boolean, false)
    ) THEN
      RETURN jsonb_build_object('success', false, 'message', 'غير مصرح بعرض الأرباح');
    END IF;
  END IF;

  -- Invoice-level data with returns subtracted
  SELECT jsonb_agg(inv_data ORDER BY (inv_data->>'date') DESC) INTO v_invoices FROM (
    SELECT jsonb_build_object(
      'invoice_id', i.id,
      'invoice_number', i.invoice_number,
      'date', i.created_at,
      'total_revenue', i.net_amount - COALESCE(ret_sum.ret_total, 0),
      'total_cost', COALESCE(SUM(
        CASE WHEN p.purchase_price > 0 THEN p.purchase_price * ii.quantity ELSE 0 END
      ), 0) - COALESCE(ret_cost.ret_cost_total, 0),
      'profit', (i.net_amount - COALESCE(ret_sum.ret_total, 0)) - (COALESCE(SUM(
        CASE WHEN p.purchase_price > 0 THEN p.purchase_price * ii.quantity ELSE 0 END
      ), 0) - COALESCE(ret_cost.ret_cost_total, 0)),
      'return_amount', COALESCE(ret_sum.ret_total, 0),
      'customer_name', COALESCE(c.name, 'زبون عابر')
    ) as inv_data
    FROM invoices i
    JOIN invoice_items ii ON ii.invoice_id = i.id
    LEFT JOIN products p ON p.id = ii.product_id
    LEFT JOIN customers c ON c.id = i.customer_id
    LEFT JOIN (
      SELECT ir.invoice_id, SUM(ir.total_return_amount) as ret_total
      FROM invoice_returns ir
      GROUP BY ir.invoice_id
    ) ret_sum ON ret_sum.invoice_id = i.id
    LEFT JOIN (
      SELECT ir.invoice_id,
        SUM(ri.quantity_returned * COALESCE(p2.purchase_price, 0)) as ret_cost_total
      FROM invoice_return_items ri
      JOIN invoice_returns ir ON ir.id = ri.return_id
      LEFT JOIN products p2 ON p2.id = ri.product_id
      GROUP BY ir.invoice_id
    ) ret_cost ON ret_cost.invoice_id = i.id
    WHERE i.status = 'PAID'
      AND i.created_at::date >= p_start_date
      AND i.created_at::date <= p_end_date
      AND (v_user.role = 'ADMIN' OR i.warehouse_id = v_user.warehouse_id)
    GROUP BY i.id, i.invoice_number, i.created_at, i.net_amount, c.name, ret_sum.ret_total, ret_cost.ret_cost_total
  ) sub;

  -- Totals: revenue, cost (minus return cost), returns
  SELECT
    COALESCE(SUM(i.net_amount), 0),
    COALESCE(SUM(sub_cost.cost), 0),
    COALESCE(SUM(ret_totals.ret_total), 0),
    COALESCE(SUM(ret_cost_totals.ret_cost_total), 0)
  INTO v_total_revenue, v_total_cost, v_total_returns, v_total_return_cost
  FROM invoices i
  LEFT JOIN LATERAL (
    SELECT COALESCE(SUM(
      CASE WHEN p.purchase_price > 0 THEN p.purchase_price * ii.quantity ELSE 0 END
    ), 0) as cost
    FROM invoice_items ii
    LEFT JOIN products p ON p.id = ii.product_id
    WHERE ii.invoice_id = i.id
  ) sub_cost ON true
  LEFT JOIN LATERAL (
    SELECT COALESCE(SUM(ir.total_return_amount), 0) as ret_total
    FROM invoice_returns ir
    WHERE ir.invoice_id = i.id
  ) ret_totals ON true
  LEFT JOIN LATERAL (
    SELECT COALESCE(SUM(ri.quantity_returned * COALESCE(p2.purchase_price, 0)), 0) as ret_cost_total
    FROM invoice_return_items ri
    JOIN invoice_returns ir ON ir.id = ri.return_id
    LEFT JOIN products p2 ON p2.id = ri.product_id
    WHERE ir.invoice_id = i.id
  ) ret_cost_totals ON true
  WHERE i.status = 'PAID'
    AND i.created_at::date >= p_start_date
    AND i.created_at::date <= p_end_date
    AND (v_user.role = 'ADMIN' OR i.warehouse_id = v_user.warehouse_id);

  v_total_cost := v_total_cost - v_total_return_cost;
  v_total_profit := (v_total_revenue - v_total_returns) - v_total_cost;

  -- Top 10 products by profit (subtract returns)
  SELECT jsonb_agg(prod_data) INTO v_top_products FROM (
    SELECT jsonb_build_object(
      'product_name', ii.product_name,
      'total_quantity', SUM(ii.quantity) - COALESCE(ret_qty.ret_quantity, 0),
      'total_revenue', SUM(ii.subtotal) - COALESCE(ret_amt.ret_amount, 0),
      'total_cost', COALESCE(SUM(p.purchase_price * ii.quantity), 0) - COALESCE(ret_cost_prod.ret_cost, 0),
      'total_profit', (SUM(ii.subtotal) - COALESCE(ret_amt.ret_amount, 0)) - (COALESCE(SUM(p.purchase_price * ii.quantity), 0) - COALESCE(ret_cost_prod.ret_cost, 0))
    ) as prod_data
    FROM invoice_items ii
    JOIN invoices i ON i.id = ii.invoice_id
    LEFT JOIN products p ON p.id = ii.product_id
    LEFT JOIN (
      SELECT ri.product_name, SUM(ri.quantity_returned) as ret_quantity
      FROM invoice_return_items ri
      JOIN invoice_returns ir ON ir.id = ri.return_id
      JOIN invoices i2 ON i2.id = ir.invoice_id
      WHERE i2.status = 'PAID'
        AND i2.created_at::date >= p_start_date
        AND i2.created_at::date <= p_end_date
      GROUP BY ri.product_name
    ) ret_qty ON ret_qty.product_name = ii.product_name
    LEFT JOIN (
      SELECT ri.product_name, SUM(ri.return_amount) as ret_amount
      FROM invoice_return_items ri
      JOIN invoice_returns ir ON ir.id = ri.return_id
      JOIN invoices i2 ON i2.id = ir.invoice_id
      WHERE i2.status = 'PAID'
        AND i2.created_at::date >= p_start_date
        AND i2.created_at::date <= p_end_date
      GROUP BY ri.product_name
    ) ret_amt ON ret_amt.product_name = ii.product_name
    LEFT JOIN (
      SELECT ri.product_name, SUM(ri.quantity_returned * COALESCE(p2.purchase_price, 0)) as ret_cost
      FROM invoice_return_items ri
      JOIN invoice_returns ir ON ir.id = ri.return_id
      JOIN invoices i2 ON i2.id = ir.invoice_id
      LEFT JOIN products p2 ON p2.id = ri.product_id
      WHERE i2.status = 'PAID'
        AND i2.created_at::date >= p_start_date
        AND i2.created_at::date <= p_end_date
      GROUP BY ri.product_name
    ) ret_cost_prod ON ret_cost_prod.product_name = ii.product_name
    WHERE i.status = 'PAID'
      AND i.created_at::date >= p_start_date
      AND i.created_at::date <= p_end_date
      AND (v_user.role = 'ADMIN' OR i.warehouse_id = v_user.warehouse_id)
    GROUP BY ii.product_name, ret_qty.ret_quantity, ret_amt.ret_amount, ret_cost_prod.ret_cost
    ORDER BY ((SUM(ii.subtotal) - COALESCE(ret_amt.ret_amount, 0)) - (COALESCE(SUM(p.purchase_price * ii.quantity), 0) - COALESCE(ret_cost_prod.ret_cost, 0))) DESC
    LIMIT 10
  ) sub2;

  RETURN jsonb_build_object(
    'success', true,
    'total_revenue', v_total_revenue,
    'total_cost', v_total_cost,
    'total_profit', v_total_profit,
    'total_returns', v_total_returns,
    'invoices', COALESCE(v_invoices, '[]'::jsonb),
    'top_products', COALESCE(v_top_products, '[]'::jsonb)
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.get_profits_report(UUID, DATE, DATE) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_profits_report(UUID, DATE, DATE) TO anon, authenticated;

-- ============================================
-- 2. Admin-only permanent invoice deletion with password verification
-- ============================================
CREATE OR REPLACE FUNCTION public.delete_invoice_permanently(
  p_admin_id UUID,
  p_admin_password TEXT,
  p_invoice_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_admin RECORD;
  v_invoice RECORD;
  v_item RECORD;
BEGIN
  -- Verify admin user
  SELECT * INTO v_admin FROM users WHERE id = p_admin_id AND is_active = true;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'message', 'المستخدم غير موجود');
  END IF;

  -- Verify admin role
  IF v_admin.role != 'ADMIN' THEN
    RETURN jsonb_build_object('success', false, 'message', 'هذه العملية متاحة للمدير فقط');
  END IF;

  -- Verify admin password
  IF v_admin.password_hash != crypt(p_admin_password, v_admin.password_hash) THEN
    RETURN jsonb_build_object('success', false, 'message', 'كلمة المرور غير صحيحة');
  END IF;

  -- Get invoice
  SELECT * INTO v_invoice FROM invoices WHERE id = p_invoice_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'message', 'الفاتورة غير موجودة');
  END IF;

  -- Restore stock for all invoice items
  FOR v_item IN SELECT product_id, quantity FROM invoice_items WHERE invoice_id = p_invoice_id AND product_id IS NOT NULL
  LOOP
    UPDATE products
    SET quantity_in_stock = quantity_in_stock + v_item.quantity
    WHERE id = v_item.product_id;
  END LOOP;

  -- Delete return items for this invoice's returns
  DELETE FROM invoice_return_items
  WHERE return_id IN (SELECT id FROM invoice_returns WHERE invoice_id = p_invoice_id);

  -- Delete returns
  DELETE FROM invoice_returns WHERE invoice_id = p_invoice_id;

  -- Delete invoice items
  DELETE FROM invoice_items WHERE invoice_id = p_invoice_id;

  -- Delete the invoice itself
  DELETE FROM invoices WHERE id = p_invoice_id;

  RETURN jsonb_build_object('success', true, 'message', 'تم حذف الفاتورة نهائياً');
END;
$$;

REVOKE EXECUTE ON FUNCTION public.delete_invoice_permanently(UUID, TEXT, UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.delete_invoice_permanently(UUID, TEXT, UUID) TO anon, authenticated;

-- ============================================
-- 3. RPC to update system settings (bypasses RLS for admin)
-- ============================================
CREATE OR REPLACE FUNCTION public.update_system_setting(
  p_user_id UUID,
  p_setting_key TEXT,
  p_setting_value TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user RECORD;
  v_existing RECORD;
BEGIN
  -- Verify user
  SELECT * INTO v_user FROM users WHERE id = p_user_id AND is_active = true;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'message', 'المستخدم غير موجود');
  END IF;

  -- Verify admin role
  IF v_user.role != 'ADMIN' THEN
    RETURN jsonb_build_object('success', false, 'message', 'غير مصرح');
  END IF;

  -- Check if setting exists
  SELECT * INTO v_existing FROM system_settings WHERE setting_key = p_setting_key;

  IF FOUND THEN
    UPDATE system_settings
    SET setting_value = p_setting_value, updated_at = now()
    WHERE setting_key = p_setting_key;
  ELSE
    INSERT INTO system_settings (setting_key, setting_value)
    VALUES (p_setting_key, p_setting_value);
  END IF;

  RETURN jsonb_build_object('success', true);
END;
$$;

REVOKE EXECUTE ON FUNCTION public.update_system_setting(UUID, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.update_system_setting(UUID, TEXT, TEXT) TO anon, authenticated;

-- ============================================
-- 4. RPC to verify wholesale password
-- ============================================
CREATE OR REPLACE FUNCTION public.verify_wholesale_password(
  p_password TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_stored_value TEXT;
BEGIN
  SELECT setting_value INTO v_stored_value
  FROM system_settings
  WHERE setting_key = 'wholesale_password';

  IF v_stored_value IS NULL OR v_stored_value = '' THEN
    RETURN jsonb_build_object('success', false, 'message', 'لم يتم تعيين كلمة سر للجملة');
  END IF;

  IF p_password = v_stored_value THEN
    RETURN jsonb_build_object('success', true);
  ELSE
    RETURN jsonb_build_object('success', false, 'message', 'كلمة السر غير صحيحة');
  END IF;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.verify_wholesale_password(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.verify_wholesale_password(TEXT) TO anon, authenticated;
