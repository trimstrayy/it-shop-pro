create or replace function public.complete_sale(
  p_invoice jsonb,
  p_items jsonb,
  p_deliveries jsonb,
  p_tracking_events jsonb
)
returns void
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
declare
  v_profile_id uuid;
  v_tenant_id uuid;
  v_line record;
  v_product_name text;
  v_product_code text;
  v_product_type text;
  v_product_status text;
  v_stock_quantity integer;
  v_license_quantity integer;
begin
  if auth.uid() is null then
    raise exception 'You must be signed in to complete a sale.';
  end if;

  select profile.id, profile.tenant_id
  into v_profile_id, v_tenant_id
  from public.profiles as profile
  where profile.auth_user_id = auth.uid()
    and profile.is_active = true;

  if not found or v_tenant_id is null then
    raise exception 'Your active profile is not assigned to a business account.';
  end if;

  if p_invoice is null or jsonb_typeof(p_invoice) is distinct from 'object'
    or p_items is null or jsonb_typeof(p_items) is distinct from 'array'
    or p_deliveries is null or jsonb_typeof(p_deliveries) is distinct from 'array'
    or p_tracking_events is null or jsonb_typeof(p_tracking_events) is distinct from 'array' then
    raise exception 'Sale data is incomplete.';
  end if;

  if nullif(p_invoice->>'quotation_id', '') is not null and not exists (
    select 1
    from public.quotations as quotation
    where quotation.id = (p_invoice->>'quotation_id')::uuid
      and quotation.tenant_id = v_tenant_id
  ) then
    raise exception 'The quotation does not belong to your business account.';
  end if;

  if jsonb_array_length(p_items) = 0 then
    raise exception 'A sale must contain at least one item.';
  end if;

  if exists (
    select 1
    from jsonb_to_recordset(p_items) as item(quantity integer)
    where item.quantity is null or item.quantity <= 0
  ) then
    raise exception 'Sale item quantities must be greater than zero.';
  end if;

  select item.product_name
  into v_product_name
  from jsonb_to_recordset(p_items) as item(
    product_id uuid,
    product_name text,
    is_service boolean
  )
  where item.product_id is null
    and coalesce(item.is_service, false) = false
  limit 1;

  if found then
    raise exception 'Product "%" no longer has a valid product ID. Remove it from the sale and add it again.',
      coalesce(v_product_name, 'Unknown item');
  end if;

  -- Lock and validate every referenced product before any sale rows are written.
  for v_line in
    select item.product_id, max(item.product_name) as product_name, sum(item.quantity)::integer as quantity
    from jsonb_to_recordset(p_items) as item(
      product_id uuid,
      product_name text,
      quantity integer
    )
    where item.product_id is not null
    group by item.product_id
    order by item.product_id
  loop
    select product.name, product.product_code, product.type::text, product.status::text,
      product.stock_quantity, product.license_quantity
    into v_product_name, v_product_code, v_product_type, v_product_status,
      v_stock_quantity, v_license_quantity
    from public.products as product
    where product.id = v_line.product_id
    for update;

    if not found then
      raise exception 'Product "%" (%) no longer exists. Remove it from the sale and add it again.',
        coalesce(v_line.product_name, v_line.product_id::text), v_line.product_id;
    end if;

    if v_product_status <> 'active' then
      raise exception 'Product "%" is inactive and cannot be sold.', v_product_name;
    end if;

    if v_product_type = 'software' then
      if coalesce(v_license_quantity, 0) < v_line.quantity then
        raise exception 'Not enough licenses for "%". Available: %, requested: %.',
          v_product_name, coalesce(v_license_quantity, 0), v_line.quantity;
      end if;
    elsif coalesce(v_stock_quantity, 0) < v_line.quantity then
      raise exception 'Not enough stock for "%". Available: %, requested: %.',
        v_product_name, coalesce(v_stock_quantity, 0), v_line.quantity;
    end if;
  end loop;

  insert into public.invoices (
    id, tenant_id, invoice_number, quotation_id, customer_id,
    client_name, client_email, client_phone, client_address,
    subtotal, total_discount, total_tax, grand_total,
    amount_paid, amount_due, payment_mode, status, created_by, paid_at
  )
  select invoice.id, v_tenant_id, invoice.invoice_number, invoice.quotation_id, invoice.customer_id,
    invoice.client_name, invoice.client_email, invoice.client_phone, invoice.client_address,
    invoice.subtotal, invoice.total_discount, invoice.total_tax, invoice.grand_total,
    invoice.amount_paid, invoice.amount_due,
    invoice.payment_mode::public.payment_mode,
    invoice.status::public.invoice_status,
    v_profile_id, invoice.paid_at
  from jsonb_to_record(p_invoice) as invoice(
    id uuid,
    invoice_number text,
    quotation_id uuid,
    customer_id uuid,
    client_name text,
    client_email text,
    client_phone text,
    client_address text,
    subtotal numeric,
    total_discount numeric,
    total_tax numeric,
    grand_total numeric,
    amount_paid numeric,
    amount_due numeric,
    payment_mode text,
    status text,
    paid_at timestamptz
  );

  insert into public.invoice_items (
    id, tenant_id, invoice_id, product_id, product_code, product_name,
    quantity, unit_price, cost_price, tax_percent, discount, line_total
  )
  select item.id, v_tenant_id, (p_invoice->>'id')::uuid, item.product_id,
    item.product_code, item.product_name, item.quantity, item.unit_price,
    item.cost_price, item.tax_percent, item.discount, item.line_total
  from jsonb_to_recordset(p_items) as item(
    id uuid,
    product_id uuid,
    product_code text,
    product_name text,
    quantity integer,
    unit_price numeric,
    cost_price numeric,
    tax_percent numeric,
    discount numeric,
    line_total numeric
  );

  if exists (
    select 1
    from jsonb_to_recordset(p_tracking_events) as event(delivery_id uuid)
    where not exists (
      select 1
      from jsonb_to_recordset(p_deliveries) as delivery(id uuid)
      where delivery.id = event.delivery_id
    )
  ) then
    raise exception 'Tracking events must belong to deliveries created in this sale.';
  end if;

  insert into public.deliveries (
    id, tenant_id, invoice_id, invoice_number, product_code, product_name,
    quantity, current_stage, status, recipient_name, recipient_phone,
    delivery_address, notes
  )
  select delivery.id, v_tenant_id, (p_invoice->>'id')::uuid, delivery.invoice_number,
    delivery.product_code, delivery.product_name, delivery.quantity,
    delivery.current_stage::public.delivery_stage,
    delivery.status::public.delivery_status,
    delivery.recipient_name, delivery.recipient_phone, delivery.delivery_address,
    delivery.notes
  from jsonb_to_recordset(p_deliveries) as delivery(
    id uuid,
    invoice_id uuid,
    invoice_number text,
    product_code text,
    product_name text,
    quantity integer,
    current_stage text,
    status text,
    recipient_name text,
    recipient_phone text,
    delivery_address text,
    notes text
  );

  insert into public.delivery_tracking_events (
    id, tenant_id, delivery_id, stage, timestamp, notes, updated_by
  )
  select event.id, v_tenant_id, event.delivery_id,
    event.stage::public.delivery_stage, event.timestamp, event.notes, v_profile_id
  from jsonb_to_recordset(p_tracking_events) as event(
    id uuid,
    delivery_id uuid,
    stage text,
    timestamp timestamptz,
    notes text
  );

  for v_line in
    select item.product_id, sum(item.quantity)::integer as quantity,
      max(product.type::text) as product_type
    from jsonb_to_recordset(p_items) as item(product_id uuid, quantity integer)
    join public.products as product on product.id = item.product_id
    group by item.product_id
    order by item.product_id
  loop
    v_product_type := v_line.product_type;

    if v_line.product_id is null then
      continue;
    end if;

    if v_product_type = 'software' then
      update public.products
      set license_quantity = license_quantity - v_line.quantity,
        updated_at = now()
      where id = v_line.product_id
      returning name, product_code into v_product_name, v_product_code;
    else
      update public.products
      set stock_quantity = stock_quantity - v_line.quantity,
        updated_at = now()
      where id = v_line.product_id
      returning name, product_code into v_product_name, v_product_code;
    end if;

    if not found then
      raise exception 'Stock for product "%" could not be updated.', v_product_name;
    end if;

    insert into public.inventory_logs (
      id, tenant_id, product_id, product_code, product_name, change,
      reason, user_id, user_name, timestamp, notes
    ) values (
      gen_random_uuid(), v_tenant_id, v_line.product_id, v_product_code, v_product_name,
      -v_line.quantity, 'sale', v_profile_id, 'System', now(),
      'Invoice ' || (p_invoice->>'invoice_number')
    );
  end loop;
end;
$$;

revoke all on function public.complete_sale(jsonb, jsonb, jsonb, jsonb) from public, anon;
grant execute on function public.complete_sale(jsonb, jsonb, jsonb, jsonb) to authenticated;

notify pgrst, 'reload schema';