-- ============================================================================
-- Test 16: hardening B2B de las migraciones 0031, 0032 y 0033
--   - columnas nuevas (catálogo genérico + logo)
--   - trigger: una línea no puede ser de un proveedor distinto al del pedido
--   - trigger: mismo proveedor -> se acepta
--   - privilegios: authenticated no puede escribir pedidos/pedido_lineas
--   - fn_proveedor_admite_pedidos respeta solo_catalogo
--   - crear_pedido rechaza proveedor solo_catalogo y respeta cantidad_minima
--   - editar_pedido respeta cantidad_minima
--   - RPCs de catálogo y proveedores exponen logo_url, solo_catalogo,
--     unidad_etiqueta y cantidad_minima
-- ============================================================================
BEGIN;

SELECT plan(18);

CREATE SCHEMA IF NOT EXISTS tests;

CREATE OR REPLACE FUNCTION tests.authenticate_as(p_sub UUID)
RETURNS VOID
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM set_config('request.jwt.claims', json_build_object('sub', p_sub::text)::text, TRUE);
END;
$$;

GRANT USAGE ON SCHEMA tests TO anon, authenticated;
GRANT EXECUTE ON FUNCTION tests.authenticate_as(UUID) TO anon, authenticated;

-- ---------------------------------------------------------------------------
-- 1. Columnas nuevas
-- ---------------------------------------------------------------------------
SELECT has_column('public', 'productos', 'unidad_etiqueta',
    'productos.unidad_etiqueta existe');
SELECT has_column('public', 'productos', 'cantidad_minima',
    'productos.cantidad_minima existe');
SELECT has_column('public', 'proveedores', 'solo_catalogo',
    'proveedores.solo_catalogo existe');
SELECT has_column('public', 'proveedores', 'logo_url',
    'proveedores.logo_url existe');

-- ---------------------------------------------------------------------------
-- 2. Datos de apoyo: un pedido del proveedor Eider (postgres salta RLS)
-- ---------------------------------------------------------------------------
INSERT INTO pedidos (cliente_id, creado_por, comercial_id, proveedor_id, observaciones)
VALUES (
    '33333333-3333-4333-8333-333333333333',
    '33333333-3333-4333-8333-333333333333',
    '22222222-2222-4222-8222-222222222222',
    '91000000-0000-4000-8000-000000000004', -- Eider Biomasa
    'test 16 hardening'
);

-- Producto de OTRO proveedor (Fansa) y producto del mismo proveedor (Eider).
CREATE TEMP TABLE tmp_ids AS
SELECT
    (SELECT id FROM pedidos ORDER BY created_at DESC LIMIT 1) AS pedido_id,
    (SELECT id FROM productos WHERE proveedor_id = '91000000-0000-4000-8000-000000000005' AND borrado = FALSE LIMIT 1) AS producto_fansa,
    (SELECT id FROM productos WHERE proveedor_id = '91000000-0000-4000-8000-000000000004' AND borrado = FALSE LIMIT 1) AS producto_eider;

-- ---------------------------------------------------------------------------
-- 3. El trigger rechaza una línea de proveedor distinto al del pedido
--    (caso del bug: el pedido es de A y la línea es de B).
-- ---------------------------------------------------------------------------
SELECT throws_like(
    format($q$
        INSERT INTO pedido_lineas (pedido_id, producto_id, referencia_producto, nombre_producto,
            cantidad, precio_unitario, descuento_porcentaje, descuento_origen, descuento_importe,
            iva_porcentaje, base_imponible, cuota_iva, total_linea)
        VALUES (%L, %L, 'TEST-16', 'Producto ajeno', 1, 100, 0, 'ninguno', 0, 0, 100, 0, 100)
    $q$, (SELECT pedido_id FROM tmp_ids), (SELECT producto_fansa FROM tmp_ids)),
    '%pertenece a otro proveedor distinto al del pedido%',
    'se rechaza una línea de proveedor distinto al del pedido'
);

-- ---------------------------------------------------------------------------
-- 4. La misma línea con producto del proveedor correcto se acepta
-- ---------------------------------------------------------------------------
SELECT lives_ok(
    format($q$
        INSERT INTO pedido_lineas (pedido_id, producto_id, referencia_producto, nombre_producto,
            cantidad, precio_unitario, descuento_porcentaje, descuento_origen, descuento_importe,
            iva_porcentaje, base_imponible, cuota_iva, total_linea)
        VALUES (%L, %L, 'TEST-16', 'Producto propio', 1, 100, 0, 'ninguno', 0, 0, 100, 0, 100)
    $q$, (SELECT pedido_id FROM tmp_ids), (SELECT producto_eider FROM tmp_ids)),
    'se acepta una línea del proveedor correcto'
);

-- ---------------------------------------------------------------------------
-- 5. Escrituras directas revocadas para authenticated
-- ---------------------------------------------------------------------------
SELECT ok(
    NOT has_table_privilege('authenticated', 'public.pedidos', 'INSERT'),
    'authenticated no puede insertar en pedidos'
);
SELECT ok(
    NOT has_table_privilege('authenticated', 'public.pedido_lineas', 'INSERT'),
    'authenticated no puede insertar en pedido_lineas'
);
SELECT ok(
    has_table_privilege('authenticated', 'public.pedidos', 'SELECT'),
    'authenticated conserva SELECT en pedidos'
);

-- ---------------------------------------------------------------------------
-- 6. fn_proveedor_admite_pedidos respeta solo_catalogo
-- ---------------------------------------------------------------------------
UPDATE proveedores SET solo_catalogo = TRUE
WHERE id = '91000000-0000-4000-8000-000000000004';

SELECT ok(NOT fn_proveedor_admite_pedidos('91000000-0000-4000-8000-000000000004'),
    'un proveedor solo_catalogo no admite pedidos');

SELECT ok(fn_proveedor_admite_pedidos('91000000-0000-4000-8000-000000000005'),
    'un proveedor normal sí admite pedidos');

-- ---------------------------------------------------------------------------
-- 7. crear_pedido rechaza proveedor solo_catalogo (Eider sigue en TRUE)
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SELECT tests.authenticate_as('33333333-3333-4333-8333-333333333333');

SELECT throws_like(
    $q$ SELECT * FROM crear_pedido(
            NULL,
            '[{"producto_id":"f1000000-0000-4000-8000-000000000002","cantidad":1}]'::jsonb,
            NULL
        ) $q$,
    '%solo de catálogo%',
    'crear_pedido rechaza pedidos de proveedor solo_catalogo'
);

-- ---------------------------------------------------------------------------
-- 8. crear_pedido y editar_pedido validan productos.cantidad_minima
-- ---------------------------------------------------------------------------
RESET ROLE;
UPDATE proveedores SET solo_catalogo = FALSE
WHERE id = '91000000-0000-4000-8000-000000000004';

UPDATE productos SET cantidad_minima = 5, unidad_etiqueta = 'saco'
WHERE id = 'f1000000-0000-4000-8000-000000000002';

SET LOCAL ROLE authenticated;
SELECT tests.authenticate_as('33333333-3333-4333-8333-333333333333');

SELECT throws_like(
    $q$ SELECT * FROM crear_pedido(
            NULL,
            '[{"producto_id":"f1000000-0000-4000-8000-000000000002","cantidad":3}]'::jsonb,
            NULL
        ) $q$,
    '%cantidad mínima%5 saco%',
    'crear_pedido rechaza cantidad inferior a cantidad_minima'
);

CREATE TEMP TABLE tmp_pedido_min AS
SELECT * FROM crear_pedido(
    NULL,
    '[{"producto_id":"f1000000-0000-4000-8000-000000000002","cantidad":5}]'::jsonb,
    'cumple mínimo'
);

SELECT ok(
    EXISTS (SELECT 1 FROM tmp_pedido_min),
    'crear_pedido acepta cantidad igual o superior a cantidad_minima'
);

SELECT throws_like(
    $q$ SELECT editar_pedido(
            (SELECT pedido_id FROM tmp_pedido_min),
            '[{"producto_id":"f1000000-0000-4000-8000-000000000002","cantidad":2}]'::jsonb
        ) $q$,
    '%cantidad mínima%5 saco%',
    'editar_pedido rechaza bajar la cantidad por debajo de cantidad_minima'
);

-- ---------------------------------------------------------------------------
-- 9. RPCs de catálogo y proveedores exponen logo_url, solo_catalogo,
--    unidad_etiqueta y cantidad_minima (0033)
-- ---------------------------------------------------------------------------
RESET ROLE;
UPDATE proveedores
SET logo_url = 'https://ejemplo.test/logo-eider.png', solo_catalogo = TRUE
WHERE id = '91000000-0000-4000-8000-000000000004';

SET LOCAL ROLE authenticated;
SELECT tests.authenticate_as('33333333-3333-4333-8333-333333333333');

SELECT results_eq(
    $q$ SELECT logo_url, solo_catalogo
        FROM fn_proveedores_visibles()
        WHERE id = '91000000-0000-4000-8000-000000000004' $q$,
    $$ VALUES ('https://ejemplo.test/logo-eider.png'::text, TRUE) $$,
    'fn_proveedores_visibles expone logo_url y solo_catalogo'
);

SELECT ok(
    (SELECT EXISTS (
        SELECT 1
        FROM jsonb_array_elements(fn_catalogo_snapshot() -> 'productos') p
        WHERE p ->> 'producto_id' = 'f1000000-0000-4000-8000-000000000002'
          AND p ->> 'unidad_etiqueta' = 'saco'
          AND (p ->> 'cantidad_minima')::int = 5
          AND (p ->> 'proveedor_solo_catalogo')::boolean = TRUE
    )),
    'fn_catalogo_snapshot incluye unidad_etiqueta, cantidad_minima y proveedor_solo_catalogo'
);

SELECT results_eq(
    $q$ SELECT unidad_etiqueta, cantidad_minima, proveedor_solo_catalogo
        FROM fn_producto_detalle('f1000000-0000-4000-8000-000000000002') $q$,
    $$ VALUES ('saco'::text, 5, TRUE) $$,
    'fn_producto_detalle expone unidad_etiqueta, cantidad_minima y proveedor_solo_catalogo'
);

SELECT * FROM finish();
ROLLBACK;
