-- Add total item cost and delivery charges to inventory records.
alter table public.inventory add column if not exists total_cost numeric(12,2);
alter table public.inventory add column if not exists delivery_charges numeric(12,2) not null default 0;

update public.inventory
set total_cost = round(coalesce(quantity_added, 0) * coalesce(unit_cost, 0) + coalesce(delivery_charges, 0), 2)
where (quantity_added is not null and unit_cost is not null) or delivery_charges > 0;

notify pgrst, 'reload schema';
