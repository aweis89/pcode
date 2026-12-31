create table customers (id serial primary key, email text unique not null);
create table products (id serial primary key, name text not null, price integer not null);
create table orders (
    id serial primary key,
    customer_id integer not null references customers,
    total integer not null,
    status text not null
);
create table order_lines (
    order_id integer not null references orders,
    product_id integer not null references products,
    quantity integer not null,
    primary key (order_id, product_id)
);
