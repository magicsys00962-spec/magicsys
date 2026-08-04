/*
# Add sku_code, unit, and size columns to invoice_items

1. Modified Tables
- `invoice_items`
  - `sku_code` (TEXT) — stores the product's SKU code at time of sale
  - `unit` (TEXT) — stores the product's unit at time of sale (e.g. piece, box, meter, kg)
  - `size` (TEXT) — stores the product's dimensions string at time of sale (e.g. "120 × 60 × 2")

2. Notes
- All three columns are nullable so existing invoice_items rows remain valid.
- The frontend already joins with products as a fallback, so this is a forward-looking improvement.
*/

ALTER TABLE invoice_items
  ADD COLUMN IF NOT EXISTS sku_code TEXT,
  ADD COLUMN IF NOT EXISTS unit TEXT,
  ADD COLUMN IF NOT EXISTS size TEXT;
