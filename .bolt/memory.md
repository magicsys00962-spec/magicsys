# Project memory

## Product intent & audience

- Arabic-language inventory/ERP-style web app (Vite + React) managing materials/products, invoices, clients, projects, color-based stock, transfer requests, and craftsman ("صنايعي") special pricing.
- Users appear to be business owners/staff doing data entry in Arabic (RTL context implied).

## Brand personality & voice

- Functional business tool; Arabic UI copy and responses.

## Visual design & UX direction

- JSX with Tailwind, lucide-react icons (per `.bolt/prompt` global instructions).

## Decisions, constraints & rationale

- Stack: Vite + React; Supabase/Postgres-style database with relational tables (products, invoice items, categories, colors, color stock, transfer requests, craftsman prices, users, clients, projects).
- Deleted all material-related seed/demo data at user request: 152 products, 113 demo invoice items, all categories and colors, plus dependent data (color stock, transfer requests, craftsman special prices). Invoices themselves were empty and untouched; users, clients, and projects preserved.
- Database is now intentionally empty of materials — ready for real product entry by the user.

## Open questions & assumptions

- Assumed "بيانات المواد" covers products + all dependent records; invoices/clients/projects intentionally kept.
- Whether the user will re-import real data manually or expects import tooling is unknown.