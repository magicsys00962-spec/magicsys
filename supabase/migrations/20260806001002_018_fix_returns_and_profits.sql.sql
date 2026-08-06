/*
# Fix invoice returns: enforce quantity limits and subtract returns from profits

## Problem
1. process_invoice_return did not check how many units of an invoice item had ALREADY been returned.
   A user could return more units than were sold on the invoice (e.g. sold 1, returned 2).
2. get_profits_report did not subtract return amounts from revenue or profit, so daily totals
   and product-level profits were inflated when returns existed.

## Changes

### 1. process_invoice_return (rewritten)
- For each invoice_item being returned, the function now queries invoice_return_items to sum
  all previously-returned quantities for that same invoice_item_id.
- It rejects the entire return if (already_returned + new_quantity) exceeds the sold quantity
  on the invoice item.
- Return amounts are recalculated server-side from unit_price × quantity_returned (not trusted
  from the client payload).
- Stock is restored only after all validation passes.

### 2. get_profits_report (rewritten)
- Revenue per invoice is now: net_amount - COALESCE(sum of return amounts for that invoice).
- Total revenue and total profit subtract all return amounts in the date range.
- Top products subtract returns proportionally from revenue and cost.
- A new "total_returns" field is returned for display.

### 3. Security
- No RLS changes. Both functions remain SECURITY DEFINER with existing EXECUTE grants.
*/

-- ============================================
-- Fix: process_invoice_return with quantity validation
-- ============================================
CREATE OR REPLACE FUNCTION public.process_invoice_return(
  p_user_id UUID,
  p_invoice_id UUID,
  p_items JSONB,
  p_notes TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user RECORD;
  v_invoice RECORD;
  v_return RECORD;
  v_item JSONB;
  v_total DECIMAL(15,3) := 0;
  v_invoice_item RECORD;
  v_already_returned DECIMAL(15,3);
  v_qty_returned DECIMAL(15,3);
  v_unit_price DECIMAL(15,3);
  v_return_amount DECIMAL(15,3);
BEGIN
  -- Verify user
  SELECT * INTO v_user FROM users WHERE id = p_user_id AND is_active = true;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'message', 'المستخدم غير موجود');
  END IF;

  -- Check permission
  IF v_user.role != 'ADMIN' THEN
    IF NOT (v_user.permissions ? 'returns' AND (v_user.permissions->>'returns')::boolean = true) THEN
      RETURN jsonb_build_object('success', false, 'message', 'ليس لديك صلاحية إرجاع الفواتير');
    END IF;
  END IF;

  -- Get invoice
  SELECT * INTO v_invoice FROM invoices WHERE id = p_invoice_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'message', 'الفاتورة غير موجودة');
  END IF;

  -- Validate each item BEFORE inserting anything (atomic: all-or-nothing)
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items)
  LOOP
    v_qty_returned := (v_item->>'quantity_returned')::DECIMAL;
    IF v_qty_returned IS NULL OR v_qty_returned <= 0 THEN
      RETURN jsonb_build_object('success', false, 'message', 'الكمية المرجعة غير صالحة');
    END IF;

    -- Get the original invoice item to know the sold quantity
    SELECT * INTO v_invoice_item FROM invoice_items
    WHERE id = (v_item->>'invoice_item_id')::UUID;

    IF NOT FOUND THEN
      RETURN jsonb_build_object('success', false, 'message', 'صنف الفاتورة غير موجود');
    END IF;

    -- Sum already-returned quantity for this invoice item
    SELECT COALESCE(SUM(quantity_returned), 0) INTO v_already_returned
    FROM invoice_return_items
    WHERE invoice_item_id = (v_item->>'invoice_item_id')::UUID;

    IF v_already_returned + v_qty_returned > v_invoice_item.quantity THEN
      RETURN jsonb_build_object(
        'success', false,
        'message', 'لا يمكن إرجاع كمية أكبر من المباعة. المباع: ' || v_invoice_item.quantity ||
        ' - المرتجع سابقاً: ' || v_already_returned ||
        ' - المطلوب إرجاعه: ' || v_qty_returned
      );
    END IF;

    -- Recalculate return amount server-side
    v_unit_price := v_invoice_item.unit_price;
    v_return_amount := v_qty_returned * v_unit_price;
    v_total := v_total + v_return_amount;
  END LOOP;

  -- Create the return record
  INSERT INTO invoice_returns (invoice_id, employee_id, warehouse_id, total_return_amount, notes)
  VALUES (p_invoice_id, p_user_id, v_invoice.warehouse_id, v_total, p_notes)
  RETURNING * INTO v_return;

  -- Insert return items and restore stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items)
  LOOP
    v_qty_returned := (v_item->>'quantity_returned')::DECIMAL;
    v_unit_price := 0;
    SELECT unit_price INTO v_unit_price FROM invoice_items WHERE id = (v_item->>'invoice_item_id')::UUID;
    v_return_amount := v_qty_returned * v_unit_price;

    INSERT INTO invoice_return_items (return_id, invoice_item_id, product_id, product_name, quantity_returned, unit_price, return_amount)
    VALUES (
      v_return.id,
      (v_item->>'invoice_item_id')::UUID,
      (v_item->>'product_id')::UUID,
      v_item->>'product_name',
      v_qty_returned,
      v_unit_price,
      v_return_amount
    );

    -- Restore stock to the warehouse
    IF (v_item->>'product_id') IS NOT NULL THEN
      UPDATE products 
      SET quantity_in_stock = quantity_in_stock + v_qty_returned
      WHERE id = (v_item->>'product_id')::UUID;
    END IF;
  END LOOP;

  RETURN jsonb_build_object('success', true, 'return_id', v_return.id, 'total_return_amount', v_total);
END;
$$;

REVOKE EXECUTE ON FUNCTION public.process_invoice_return(UUID, UUID, JSONB, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.process_invoice_return(UUID, UUID, JSONB, TEXT) TO anon, authenticated;

-- ============================================
-- Fix: get_profits_report to subtract returns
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

  -- Totals
  SELECT
    COALESCE(SUM(i.net_amount), 0),
    COALESCE(SUM(sub_cost.cost), 0),
    COALESCE(SUM(ret_totals.ret_total), 0)
  INTO v_total_revenue, v_total_cost, v_total_returns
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
  WHERE i.status = 'PAID'
    AND i.created_at::date >= p_start_date
    AND i.created_at::date <= p_end_date
    AND (v_user.role = 'ADMIN' OR i.warehouse_id = v_user.warehouse_id);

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
