-- ============================================================================
-- Test 16: hardening B2B de la migración 0031
--   - columnas nuevas (catálogo genérico + logo)
--   - trigger: una línea no puede ser de un proveedor distinto al del pedido
--   - trigger: misma proveedor -> se acepta
--   - privilegios: authenticated no puede escribir pedidos/pedido_lineas
--   - fn_proveedor_admite_pedidos respeta solo_catalogo
-- ============================================================================
BEGIN;

SELECT plan(11);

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

SELECT * FROM finish();
ROLLBACK;
