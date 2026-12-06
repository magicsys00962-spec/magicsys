# Project memory

## Product intent & audience

- Arabic-language inventory/ERP-style web app (Vite + React) managing materials/products, invoices, clients, color-based stock, transfer requests, and craftsman ("صنايعي") special pricing.
- Users appear to be business owners/staff doing data entry in Arabic (RTL context implied).

## Brand personality & voice

- Functional business tool; Arabic UI copy and responses.

## Visual design & UX direction

- JSX with Tailwind, lucide-react icons (per `.bolt/prompt` global instructions).

## Decisions, constraints & rationale

- Stack: Vite + React; Supabase/Postgres-style database with relational tables (products, invoice items, categories, colors, color stock, transfer requests, craftsman prices, users, clients).
- Deleted all material-related seed/demo data at user request: 152 products, 113 demo invoice items, all categories and colors, plus dependent data (color stock, transfer requests, craftsman special prices). Invoices themselves were empty and untouched; users and clients preserved.
- Also deleted all project-related data at user request: projects plus their expenses, materials, and inspection requests ("طلبات المعاينة").
- Database is now empty of materials and projects — only users, clients, and invoices (empty) remain; ready for real data entry.

## Open questions & assumptions

- Deletion scope was user-directed; users/clients intentionally kept in both cleanup rounds.
- Whether the user will re-enter or import real data manually is unknown.