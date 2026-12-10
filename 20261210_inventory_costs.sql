-- Add total item cost and delivery charges to inventory records.
alter table public.inventory add column if not exists total_cost numeric(12,2);
alter table public.inventory add column if not exists delivery_charges numeric(12,2) not null default 0;

notify pgrst, 'reload schema';
