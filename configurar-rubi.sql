-- Execute este arquivo inteiro em um projeto novo. Erros desfazem a transacao.
begin;
create table public.admins (user_id uuid primary key references auth.users(id) on delete cascade);
create table public.settings (id integer primary key check(id=1), cfg jsonb not null);
create table public.products (
  id bigint primary key, name text not null, descr text not null, cat text not null,
  price numeric not null check(price>=0), promo numeric not null check(promo>=0),
  stock integer not null check(stock>=0), sku text, brand text, vars jsonb not null,
  img text, active boolean not null, feat boolean not null, t bigint not null
);
create table public.orders (
  id text primary key, request_id uuid unique not null, created timestamptz not null default now(),
  status text not null, paid boolean not null default false, data jsonb not null
);
alter table public.admins enable row level security;
alter table public.settings enable row level security;
alter table public.products enable row level security;
alter table public.orders enable row level security;
revoke all on public.admins, public.settings, public.products, public.orders from public, anon, authenticated;
grant select on public.products, public.settings to anon, authenticated;
grant select on public.admins, public.orders to authenticated;
grant insert,update,delete on public.products to authenticated;
grant insert,update on public.settings to authenticated;
grant update(status,paid,data) on public.orders to authenticated;
create policy own_admin on public.admins for select to authenticated using(user_id=(select auth.uid()));
create policy catalog on public.products for select using(active);
create policy shop_config on public.settings for select using(true);
create policy manage_products on public.products for all to authenticated using(exists(select 1 from public.admins));
create policy manage_settings on public.settings for all to authenticated using(exists(select 1 from public.admins));
create policy read_orders on public.orders for select to authenticated using(exists(select 1 from public.admins));
create policy manage_orders on public.orders for update to authenticated using(exists(select 1 from public.admins));

create function public.place_order(o jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare
  request_key uuid := (o->>'request_id')::uuid;
  receipt jsonb; cfg jsonb; item jsonb; p public.products; qty integer;
  items jsonb := '[]'; subtotal numeric := 0; fee numeric; discount numeric := 0;
  amount numeric; rule text; val text; method text; code text := upper(trim(coalesce(o->>'coupon','')));
  order_id text := 'RMP-' || gen_random_uuid()::text; initial_status text := 'Aguardando confirmação';
begin
  if request_key is null then raise exception 'Reabra a revisão do pedido.'; end if;
  perform pg_advisory_xact_lock(hashtextextended(request_key::text,0));
  select data into receipt from public.orders where request_id=request_key;
  if found then return receipt - 'note' - 'cancel' - 'hist'; end if;
  select s.cfg into strict cfg from public.settings s where id=1;
  if jsonb_typeof(o->'items') is distinct from 'array' or coalesce(jsonb_array_length(o->'items'),0) not between 1 and 100
    then raise exception 'Carrinho inválido.'; end if;
  if length(trim(coalesce(o->>'name',''))) < 3 or coalesce(o->>'tel','') !~ '^[0-9]{10,15}$'
    then raise exception 'Confira nome e telefone.'; end if;
  method := case o->>'pay' when 'PIX' then 'pix' when 'Dinheiro' then 'dinheiro'
    when 'Cartão de crédito' then 'credito' when 'Cartão de débito' then 'debito' end;
  if coalesce((cfg->'pay'->>method)::boolean,false) is false then raise exception 'Pagamento indisponível.'; end if;
  if o->>'mode'='retirada' and (cfg->>'pickup')::boolean then fee:=0;
  elsif o->>'mode'='entrega' and (cfg->>'delivery')::boolean and length(trim(o->>'addr'))>0 then
    for rule in select regexp_split_to_table(cfg->>'regions', E'\n') loop
      if translate(lower(trim(split_part(rule,':',1))),'áàãâéêíóôõúç','aaaaeeiooouc')=
         translate(lower(trim(o->>'bairro')),'áàãâéêíóôõúç','aaaaeeiooouc') then
        fee:=replace(split_part(rule,':',2),',','.')::numeric; exit;
      end if;
    end loop;
  else raise exception 'Confira a forma de entrega e o endereço.'; end if;
  for item in select value from jsonb_array_elements(o->'items') order by (value->>'id')::bigint loop
    qty := (item->>'q')::integer;
    select * into p from public.products where id=(item->>'id')::bigint for update;
    if not found or not p.active or p.price<=0 or qty is null or qty<1 or qty>p.stock then
      raise exception 'Produto indisponível ou estoque insuficiente.'; end if;
    if jsonb_array_length(p.vars)>0 and not (p.vars ? coalesce(item->>'v','')) then raise exception 'Variação indisponível.'; end if;
    amount:=case when p.promo>0 and p.promo<p.price then p.promo else p.price end;
    update public.products set stock=stock-qty where id=p.id;
    items:=items||jsonb_build_object('id',p.id,'name',p.name,'q',qty,'v',case when jsonb_array_length(p.vars)>0 then item->>'v' else '' end,'u',amount);
    subtotal:=subtotal+qty*amount;
  end loop;
  if code<>'' then
    for rule in select regexp_split_to_table(cfg->>'coupons', E'\n') loop
      if upper(trim(split_part(rule,':',1)))=code then
        val:=split_part(rule,':',2); amount:=replace(regexp_replace(val,'[^0-9.,]','','g'),',','.')::numeric;
        discount:=least(subtotal,round(case when position('%' in val)>0 then subtotal*amount/100 else amount end,2)); exit;
      end if;
    end loop;
    if discount<=0 then raise exception 'Cupom indisponível.'; end if;
  end if;
  receipt:=jsonb_build_object('id',order_id,'date',now(),'items',items,'sub',subtotal,'fee',fee,'disc',discount,
    'total',subtotal-discount+fee,'coupon',code,'mode',o->>'mode','addr',o->>'addr','pay',o->>'pay',
    'troco',o->'troco','name',o->>'name','tel',o->>'tel','obs',o->>'obs','status',initial_status,
    'paid',false,'hist',jsonb_build_array(jsonb_build_array(now(),initial_status)),'note','');
  insert into public.orders(id,request_id,status,data) values(order_id,request_key,initial_status,receipt);
  return receipt;
end $$;

create function public.order_status(oid text) returns text language sql stable security definer set search_path=''
as $$ select status from public.orders where id=oid $$;
revoke all on function public.place_order(jsonb), public.order_status(text) from public;
grant execute on function public.place_order(jsonb), public.order_status(text) to anon, authenticated;

create function public.restore_cancelled_stock() returns trigger language plpgsql set search_path='' as $$
declare item jsonb;
begin
  if old.status='Cancelado' and new.status<>old.status then raise exception 'Pedido cancelado não pode ser reaberto.'; end if;
  if new.status='Cancelado' and old.status<>'Cancelado' then
    for item in select value from jsonb_array_elements(old.data->'items') order by (value->>'id')::bigint loop
      update public.products set stock=stock+(item->>'q')::integer where id=(item->>'id')::bigint;
    end loop;
  end if;
  return new;
end $$;
create trigger restore_stock before update of status on public.orders for each row execute function public.restore_cancelled_stock();
insert into public.products select * from jsonb_populate_recordset(null::public.products, '[{"id":101,"name":"Body Splash Zafir 200ml","desc":"Marca: Face Beautiful. Categoria: Perfumes.","cat":"Perfumes","price":34.9,"promo":0,"stock":1,"sku":"RMP-001","brand":"Face Beautiful","vars":[],"img":"img/zafir.jpg","active":true,"feat":true,"demo":false,"t":101,"descr":"Marca: Face Beautiful. Categoria: Perfumes."},{"id":102,"name":"Esponja de Maquiagem Beauty","desc":"Opções: Coral, Nude.","cat":"Maquiagem","price":11.9,"promo":0,"stock":1,"sku":"RMP-002","brand":"","vars":["Coral","Nude"],"img":"img/esponja.jpg","active":true,"feat":true,"demo":false,"t":102,"descr":"Opções: Coral, Nude."},{"id":103,"name":"Lip Gloss com Chaveiro Cereja","desc":"Categoria: Maquiagem.","cat":"Maquiagem","price":22.9,"promo":0,"stock":1,"sku":"RMP-003","brand":"","vars":[],"img":"img/cereja.jpg","active":true,"feat":true,"demo":false,"t":103,"descr":"Categoria: Maquiagem."},{"id":104,"name":"Hidratante Corporal Boss e AZ","desc":"Opções: Boss 180g, Boss 120g, AZ 180g.","cat":"Higiene","price":34.9,"promo":0,"stock":1,"sku":"RMP-004","brand":"","vars":["Boss 180g","Boss 120g","AZ 180g"],"img":"img/hidr.jpg","active":true,"feat":true,"demo":false,"t":104,"descr":"Opções: Boss 180g, Boss 120g, AZ 180g."},{"id":105,"name":"Paleta de Sombra Hello Mini","desc":"Marca: Hello Mini. Categoria: Maquiagem.","cat":"Maquiagem","price":28.9,"promo":0,"stock":1,"sku":"RMP-005","brand":"Hello Mini","vars":[],"img":"img/paleta.jpg","active":true,"feat":false,"demo":false,"t":105,"descr":"Marca: Hello Mini. Categoria: Maquiagem."},{"id":106,"name":"Deo-Hidratante Frutas Vermelhas","desc":"Marca: Beauty One. Categoria: Higiene.","cat":"Higiene","price":22.9,"promo":0,"stock":1,"sku":"RMP-006","brand":"Beauty One","vars":[],"img":"img/deo.jpg","active":true,"feat":false,"demo":false,"t":106,"descr":"Marca: Beauty One. Categoria: Higiene."},{"id":107,"name":"Mini Lenço Higienizante Micelar Colágeno (8 un)","desc":"Marca: Lovely. Categoria: Skincare.","cat":"Skincare","price":8.9,"promo":0,"stock":1,"sku":"RMP-007","brand":"Lovely","vars":[],"img":"img/lenco.jpg","active":true,"feat":false,"demo":false,"t":107,"descr":"Marca: Lovely. Categoria: Skincare."},{"id":108,"name":"Lip Gloss Lady Beauty e Fauvion","desc":"Opções: Lady Beauty Celebration Glow, Fauvion.","cat":"Maquiagem","price":17.9,"promo":0,"stock":1,"sku":"RMP-008","brand":"","vars":["Lady Beauty Celebration Glow","Fauvion"],"img":"img/gloss2.jpg","active":true,"feat":false,"demo":false,"t":108,"descr":"Opções: Lady Beauty Celebration Glow, Fauvion."},{"id":109,"name":"Body Splash UU PXT 200ml","desc":"Marca: Face Beautiful. Opções: Intense, Sweet.","cat":"Perfumes","price":45.9,"promo":0,"stock":1,"sku":"RMP-009","brand":"Face Beautiful","vars":["Intense","Sweet"],"img":"img/uupxt.jpg","active":true,"feat":false,"demo":false,"t":109,"descr":"Marca: Face Beautiful. Opções: Intense, Sweet."},{"id":110,"name":"Magical Gloss Melu","desc":"Marca: Melu. Categoria: Maquiagem.","cat":"Maquiagem","price":22.9,"promo":0,"stock":1,"sku":"RMP-010","brand":"Melu","vars":[],"img":"img/melu.jpg","active":true,"feat":false,"demo":false,"t":110,"descr":"Marca: Melu. Categoria: Maquiagem."},{"id":111,"name":"Perfume Venit Power Girl e Rosé","desc":"Marca: Venit. Opções: Power Girl, Rosé.","cat":"Perfumes","price":57.9,"promo":0,"stock":1,"sku":"RMP-011","brand":"Venit","vars":["Power Girl","Rosé"],"img":"img/venit1.jpg","active":true,"feat":false,"demo":false,"t":111,"descr":"Marca: Venit. Opções: Power Girl, Rosé."},{"id":112,"name":"Perfume Venit Doré e Rouge Amour","desc":"Marca: Venit. Opções: Doré, Rouge Amour.","cat":"Perfumes","price":57.9,"promo":0,"stock":1,"sku":"RMP-012","brand":"Venit","vars":["Doré","Rouge Amour"],"img":"img/venit2.jpg","active":true,"feat":false,"demo":false,"t":112,"descr":"Marca: Venit. Opções: Doré, Rouge Amour."},{"id":113,"name":"Glass Balm 4,5g","desc":"Marca: Ruby Rose. Categoria: Maquiagem.","cat":"Maquiagem","price":25.9,"promo":0,"stock":1,"sku":"RMP-013","brand":"Ruby Rose","vars":[],"img":"img/glass.jpg","active":true,"feat":false,"demo":false,"t":113,"descr":"Marca: Ruby Rose. Categoria: Maquiagem."},{"id":114,"name":"Creme Iluminador Corporal Coconut Glow 250g","desc":"Marca: Alleva. Categoria: Skincare.","cat":"Skincare","price":45.9,"promo":0,"stock":1,"sku":"RMP-014","brand":"Alleva","vars":[],"img":"img/alleva.jpg","active":true,"feat":false,"demo":false,"t":114,"descr":"Marca: Alleva. Categoria: Skincare."},{"id":115,"name":"Bronze Body Glow 120ml","desc":"Marca: Asti. Categoria: Skincare.","cat":"Skincare","price":40.9,"promo":0,"stock":1,"sku":"RMP-015","brand":"Asti","vars":[],"img":"img/asti.jpg","active":true,"feat":false,"demo":false,"t":115,"descr":"Marca: Asti. Categoria: Skincare."},{"id":116,"name":"Flor Dourada Rosa e Roxa","desc":"Opções: Rosa, Roxa.","cat":"Acessórios","price":34.9,"promo":0,"stock":1,"sku":"RMP-016","brand":"","vars":["Rosa","Roxa"],"img":"img/flor.jpg","active":true,"feat":false,"demo":false,"t":116,"descr":"Opções: Rosa, Roxa."}]');
insert into public.settings values (1,'{"wa":"5521970799370","origin":"Rua Ana Maria, 25 - Jardim Almo, Belford Roxo, RJ","pix":"","hours":"Segunda a sábado, das 9h às 20h","insta":"","regions":"Centro: 3.00","cats":"Maquiagem,Skincare,Cabelos,Perfumes,Roupas,Acessórios,Higiene","pay":{"pix":1,"credito":1,"debito":1,"dinheiro":1},"pickup":1,"delivery":1}');
commit;
select count(*) as produtos from public.products;