-- ============================================================================
-- 0032_crear_pedido_validaciones.sql
--
-- Completa el hardening B2B de 0031 en las RPCs de escritura de pedidos:
--   1. fn_calcular_lineas: valida que cada línea cumpla productos.cantidad_minima
--      (cubre automáticamente tanto crear_pedido como editar_pedido).
--   2. crear_pedido (basada en 0023): rechaza pedidos de proveedores con
--      solo_catalogo = TRUE.
--   3. editar_pedido (basada en 0012): rechaza igualmente líneas de proveedores
--      con solo_catalogo = TRUE.
--
-- Idempotente: seguro de re-ejecutar.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. fn_calcular_lineas: añade validación de productos.cantidad_minima.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_calcular_lineas(p_cliente UUID, p_lineas JSONB)
RETURNS TABLE (
    producto_id         UUID,
    referencia_producto VARCHAR,
    nombre_producto     VARCHAR,
    cantidad            INT,
    precio_unitario     NUMERIC,
    descuento_pct       NUMERIC,
    descuento_origen    VARCHAR,
    descuento_importe   NUMERIC,
    iva_pct             NUMERIC,
    base                NUMERIC,
    cuota               NUMERIC,
    total               NUMERIC
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_item        RECORD;
    v_pre         RECORD;
    v_iva         NUMERIC(5,2) := 0.00; -- SUPUESTO MVP: fiscal pendiente (PRD §14-4)
    v_minimo      INTEGER;
    v_unidad      TEXT;
    v_nombre_prod VARCHAR;
BEGIN
    IF p_lineas IS NULL
       OR jsonb_typeof(p_lineas) <> 'array'
       OR jsonb_array_length(p_lineas) = 0 THEN
        RAISE EXCEPTION 'El pedido necesita al menos una línea';
    END IF;

    FOR v_item IN
        SELECT * FROM jsonb_to_recordset(p_lineas) AS x(producto_id UUID, cantidad INT)
    LOOP
        IF v_item.producto_id IS NULL THEN
            RAISE EXCEPTION 'Línea sin producto';
        END IF;
        IF v_item.cantidad IS NULL OR v_item.cantidad <= 0 THEN
            RAISE EXCEPTION 'Cantidad inválida en el producto %', v_item.producto_id;
        END IF;

        SELECT pr.cantidad_minima, pr.unidad_etiqueta, pr.nombre
        INTO v_minimo, v_unidad, v_nombre_prod
        FROM productos pr
        WHERE pr.id = v_item.producto_id
          AND pr.borrado = FALSE;

        IF v_minimo IS NOT NULL AND v_item.cantidad < v_minimo THEN
            RAISE EXCEPTION 'La cantidad mínima para % es % %',
                COALESCE(v_nombre_prod, v_item.producto_id::text),
                v_minimo,
                COALESCE(v_unidad, 'ud');
        END IF;

        SELECT * INTO v_pre FROM fn_calcular_precio(v_item.producto_id, p_cliente);

        SELECT v.referencia, v.nombre
        INTO referencia_producto, nombre_producto
        FROM v_productos_precio_vigente v
        WHERE v.producto_id = v_item.producto_id;

        producto_id := v_item.producto_id;
        cantidad := v_item.cantidad;
        precio_unitario := v_pre.precio_base;
        descuento_pct := v_pre.descuento_pct;
        descuento_origen := v_pre.descuento_origen;
        descuento_importe := round((v_pre.precio_base - v_pre.precio_final) * v_item.cantidad, 2);
        iva_pct := v_iva;
        base := round(v_pre.precio_final * v_item.cantidad, 2);
        cuota := 0;
        total := base + cuota;
        RETURN NEXT;
    END LOOP;
END;
$$;

-- ---------------------------------------------------------------------------
-- 2. crear_pedido (0023): rechaza proveedores con solo_catalogo = TRUE.
--    (cantidad_minima se valida en fn_calcular_lineas.)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION crear_pedido(
    p_cliente_id UUID DEFAULT NULL,
    p_lineas JSONB DEFAULT NULL,
    p_observaciones TEXT DEFAULT NULL
)
RETURNS TABLE (pedido_id UUID, numero_pedido BIGINT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid        UUID := auth.uid();
    v_rol        rol_usuario;
    v_cliente    UUID;
    v_pedido     UUID;
    v_proveedor  UUID;
    v_comercial  UUID;
    v_n_proveedores INT;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Se requiere autenticación para crear pedidos';
    END IF;

    SELECT rol INTO v_rol FROM usuarios WHERE id = v_uid AND borrado = FALSE AND activo = TRUE;
    IF v_rol IS NULL THEN
        RAISE EXCEPTION 'El usuario no tiene perfil activo';
    END IF;

    IF v_rol = 'cliente' THEN
        IF p_cliente_id IS NOT NULL AND p_cliente_id <> v_uid THEN
            RAISE EXCEPTION 'Solo puedes crear pedidos propios';
        END IF;
        v_cliente := v_uid;
    ELSIF v_rol = 'comercial' THEN
        IF p_cliente_id IS NULL OR NOT fn_comercial_responsable(p_cliente_id) THEN
            RAISE EXCEPTION 'El comercial solo puede crear pedidos para clientes asignados';
        END IF;
        v_cliente := p_cliente_id;
    ELSIF v_rol = 'admin' THEN
        IF p_cliente_id IS NULL OR NOT EXISTS (
            SELECT 1 FROM usuarios WHERE id = p_cliente_id AND rol = 'cliente' AND borrado = FALSE
        ) THEN
            RAISE EXCEPTION 'Cliente inválido para el pedido';
        END IF;
        v_cliente := p_cliente_id;
    END IF;

    -- Bloquea los productos de las líneas (FOR SHARE): serializa con la
    -- reasignación de proveedor del admin; bloqueo corto, solo durante la
    -- transacción del pedido.
    IF p_lineas IS NOT NULL AND jsonb_typeof(p_lineas) = 'array' THEN
        PERFORM 1
        FROM productos
        WHERE id IN (SELECT (l->>'producto_id')::uuid FROM jsonb_array_elements(p_lineas) l)
        FOR SHARE;

        -- Un solo proveedor por pedido (los productos sin proveedor no cuentan).
        SELECT COUNT(DISTINCT pr.proveedor_id) INTO v_n_proveedores
        FROM productos pr
        WHERE pr.id IN (SELECT (l->>'producto_id')::uuid FROM jsonb_array_elements(p_lineas) l)
          AND pr.proveedor_id IS NOT NULL;

        IF v_n_proveedores > 1 THEN
            RAISE EXCEPTION 'No se pueden mezclar proveedores en un pedido';
        END IF;

        SELECT DISTINCT pr.proveedor_id INTO v_proveedor
        FROM productos pr
        WHERE pr.id IN (SELECT (l->>'producto_id')::uuid FROM jsonb_array_elements(p_lineas) l)
          AND pr.proveedor_id IS NOT NULL;
    END IF;

    -- El proveedor debe existir, estar activo, admitir pedidos (no solo_catalogo)
    -- y estar habilitado para el comercial del cliente.
    IF v_proveedor IS NOT NULL THEN
        IF NOT EXISTS (
            SELECT 1 FROM proveedores prv
            WHERE prv.id = v_proveedor AND prv.activo = TRUE AND prv.borrado = FALSE
        ) THEN
            RAISE EXCEPTION 'El proveedor no está disponible';
        END IF;

        IF EXISTS (
            SELECT 1 FROM proveedores prv
            WHERE prv.id = v_proveedor AND prv.solo_catalogo = TRUE
        ) THEN
            RAISE EXCEPTION 'Este proveedor es solo de catálogo y no admite pedidos';
        END IF;

        SELECT id_comercial INTO v_comercial FROM usuarios WHERE id = v_cliente;
        IF v_comercial IS NULL THEN
            RAISE EXCEPTION 'El cliente no tiene comercial asignado';
        END IF;
        IF NOT EXISTS (
            SELECT 1 FROM comercial_proveedor cp
            WHERE cp.comercial_id = v_comercial
              AND cp.proveedor_id = v_proveedor
              AND cp.habilitado
        ) THEN
            RAISE EXCEPTION 'El proveedor no está habilitado para este comercial';
        END IF;
    END IF;

    PERFORM set_config('app.nota_estado', 'Pedido creado', true);

    INSERT INTO pedidos (cliente_id, creado_por, comercial_id, observaciones, proveedor_id)
    VALUES (
        v_cliente,
        v_uid, -- actor real SIEMPRE: cliente, comercial o admin
        COALESCE(
            (SELECT id_comercial FROM usuarios WHERE id = v_cliente),
            fn_comercial_defecto()
        ), -- comercial del cliente (fallback: catálogo general)
        p_observaciones,
        v_proveedor
    )
    RETURNING id INTO v_pedido;

    INSERT INTO pedido_lineas (
        pedido_id, producto_id, referencia_producto, nombre_producto, cantidad,
        precio_unitario, descuento_porcentaje, descuento_origen, descuento_importe,
        iva_porcentaje, base_imponible, cuota_iva, total_linea
    )
    SELECT v_pedido, l.* FROM fn_calcular_lineas(v_cliente, p_lineas) l;

    RETURN QUERY SELECT p.id, p.numero_pedido FROM pedidos p WHERE p.id = v_pedido;
END;
$$;

-- ---------------------------------------------------------------------------
-- 3. editar_pedido (0012): rechaza igualmente proveedores solo_catalogo = TRUE.
--    (cantidad_minima se valida en fn_calcular_lineas.)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION editar_pedido(
    p_pedido UUID,
    p_lineas JSONB DEFAULT NULL,
    p_observaciones TEXT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_pedido    RECORD;
    v_uid       UUID := auth.uid();
    v_proveedor UUID;
    v_comercial UUID;
    v_n_proveedores INT;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Se requiere autenticación';
    END IF;

    SELECT cliente_id, estado, creado_por, comercial_id, proveedor_id
    INTO v_pedido
    FROM pedidos WHERE id = p_pedido AND borrado = FALSE
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Pedido no encontrado';
    END IF;
    IF v_pedido.estado <> 'solicitado' THEN
        RAISE EXCEPTION 'Solo se pueden editar pedidos solicitados';
    END IF;

    IF NOT (fn_es_admin()
            OR v_pedido.cliente_id = v_uid
            OR fn_comercial_responsable(v_pedido.cliente_id)) THEN
        RAISE EXCEPTION 'Sin permiso para editar este pedido';
    END IF;

    -- Misma validación de proveedor que en crear_pedido.
    IF p_lineas IS NOT NULL AND jsonb_typeof(p_lineas) = 'array' THEN
        PERFORM 1
        FROM productos
        WHERE id IN (SELECT (l->>'producto_id')::uuid FROM jsonb_array_elements(p_lineas) l)
        FOR SHARE;

        SELECT COUNT(DISTINCT pr.proveedor_id) INTO v_n_proveedores
        FROM productos pr
        WHERE pr.id IN (SELECT (l->>'producto_id')::uuid FROM jsonb_array_elements(p_lineas) l)
          AND pr.proveedor_id IS NOT NULL;

        IF v_n_proveedores > 1 THEN
            RAISE EXCEPTION 'No se pueden mezclar proveedores en un pedido';
        END IF;

        SELECT DISTINCT pr.proveedor_id INTO v_proveedor
        FROM productos pr
        WHERE pr.id IN (SELECT (l->>'producto_id')::uuid FROM jsonb_array_elements(p_lineas) l)
          AND pr.proveedor_id IS NOT NULL;
    END IF;

    IF v_proveedor IS NOT NULL THEN
        IF NOT EXISTS (
            SELECT 1 FROM proveedores prv
            WHERE prv.id = v_proveedor AND prv.activo = TRUE AND prv.borrado = FALSE
        ) THEN
            RAISE EXCEPTION 'El proveedor no está disponible';
        END IF;

        IF EXISTS (
            SELECT 1 FROM proveedores prv
            WHERE prv.id = v_proveedor AND prv.solo_catalogo = TRUE
        ) THEN
            RAISE EXCEPTION 'Este proveedor es solo de catálogo y no admite pedidos';
        END IF;

        SELECT u.id_comercial INTO v_comercial FROM usuarios u WHERE u.id = v_pedido.cliente_id;
        IF v_comercial IS NULL THEN
            RAISE EXCEPTION 'El cliente no tiene comercial asignado';
        END IF;
        IF NOT EXISTS (
            SELECT 1 FROM comercial_proveedor cp
            WHERE cp.comercial_id = v_comercial
              AND cp.proveedor_id = v_proveedor
              AND cp.habilitado
        ) THEN
            RAISE EXCEPTION 'El proveedor no está habilitado para este comercial';
        END IF;
    END IF;

    -- El proveedor del pedido queda congelado: las líneas nuevas no pueden
    -- cambiarlo (solo rellenarlo si el pedido aún no lo tenía). Solo aplica
    -- cuando llegan líneas nuevas.
    IF p_lineas IS NOT NULL
       AND v_pedido.proveedor_id IS NOT NULL
       AND v_proveedor IS DISTINCT FROM v_pedido.proveedor_id THEN
        RAISE EXCEPTION 'No se puede cambiar el proveedor del pedido';
    END IF;
    IF p_lineas IS NOT NULL
       AND v_pedido.proveedor_id IS NULL
       AND v_proveedor IS NOT NULL THEN
        UPDATE pedidos SET proveedor_id = v_proveedor WHERE id = p_pedido;
    END IF;

    PERFORM set_config('app.nota_estado', 'Pedido editado', true);

    UPDATE pedidos
    SET observaciones = COALESCE(p_observaciones, observaciones)
    WHERE id = p_pedido;

    -- Solo se sustituyen las líneas cuando llegan líneas nuevas: p_lineas
    -- NULL = actualización de observaciones sin tocar las líneas.
    IF p_lineas IS NOT NULL THEN
        DELETE FROM pedido_lineas WHERE pedido_id = p_pedido; -- auditado por trigger

        INSERT INTO pedido_lineas (
            pedido_id, producto_id, referencia_producto, nombre_producto, cantidad,
            precio_unitario, descuento_porcentaje, descuento_origen, descuento_importe,
            iva_porcentaje, base_imponible, cuota_iva, total_linea
        )
        SELECT p_pedido, l.* FROM fn_calcular_lineas(v_pedido.cliente_id, p_lineas) l;
    END IF;
END;
$$;
