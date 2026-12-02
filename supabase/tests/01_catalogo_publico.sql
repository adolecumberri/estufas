-- ============================================================================
-- Test 01: catálogo público (rol anon)
-- ============================================================================
BEGIN;
SELECT plan(6);

CREATE SCHEMA IF NOT EXISTS tests;

CREATE OR REPLACE FUNCTION tests.authenticate_as(p_sub UUID)
RETURNS VOID
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM set_config('request.jwt.claims', json_build_object('sub', p_sub::text)::text, TRUE);
END;
$$;

SET LOCAL ROLE anon;

-- 1. El visitante ve los productos publicados (84 Eider + 969 Fansa activos = 1053;
--    el borrador TF-X queda oculto). Antes eran 1070: el soft-delete de los 17
--    productos Eider sin precio (bug 0030) bajó el conteo de Eider de 95 a 84
--    (las 6 estufas están asignadas a Eider desde 0014).
SELECT results_eq(
    'SELECT count(*)::int FROM productos',
    ARRAY[1053],
    'anon ve solo los productos publicados'
);

-- 2. No puede leer usuarios (privilegio revocado a anon en 0031).
SELECT throws_ok(
    'SELECT count(*)::int FROM usuarios',
    'permission denied for table usuarios',
    'anon no puede leer usuarios'
);

-- 3. No ve pedidos.
SELECT results_eq(
    'SELECT count(*)::int FROM pedidos',
    ARRAY[0],
    'anon no ve pedidos'
);

-- 4. La vista pública de precios expone UNA FILA POR PRODUCTO publicado
--    (84 Eider + 969 Fansa = 1053; antes 1070, ver nota del assert 1).
SELECT results_eq(
    'SELECT count(*)::int FROM v_productos_precio_vigente',
    ARRAY[1053],
    'la vista pública expone 1053 productos'
);

-- 5. No puede insertar pedidos directamente (privilegio revocado en 0031).
SELECT throws_ok(
    $q$ INSERT INTO pedidos (cliente_id, creado_por)
         VALUES ('33333333-3333-4333-8333-333333333333', '33333333-3333-4333-8333-333333333333') $q$,
    'permission denied for table pedidos',
    'anon no puede insertar pedidos'
);

-- 6. La vista de descuentos no está expuesta (REVOKE).
SELECT throws_ok(
    $q$ SELECT * FROM v_descuentos_cliente_producto_vigentes $q$,
    'permission denied for view v_descuentos_cliente_producto_vigentes',
    'la vista de descuentos no es accesible para anon'
);

SELECT * FROM finish();
ROLLBACK;
