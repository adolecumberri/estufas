-- ============================================================================
-- 0031_b2b_catalog_hardening.sql
--
-- Equivalente en ESTE proyecto (catálogo B2B genérico) a la migración "010"
-- pedida. Nomenclatura adaptada: no existen orders/suppliers/profiles/
-- order_items/invitations ni el bucket product-images; los equivalentes son
-- pedidos / proveedores / usuarios / pedido_lineas. No hay tabla de invitaciones
-- (el registro es público y la migración 0010 fuerza rol 'cliente') ni se usa
-- Supabase Storage (los recursos guardan URLs en `recursos`).
--
-- Objetivos:
--   1. Vincular el pedido con su proveedor de forma explícita e indexada.
--   2. Soportar catálogo genérico: unidad de venta y cantidad mínima por
--      producto; proveedor "solo catálogo" (sin pedidos).
--   3. Endurecer RLS/escrituras: los pedidos y sus líneas SOLO se escriben a
--      través de las RPC SECURITY DEFINER (nada de INSERT/UPDATE/DELETE directo
--      para anon/authenticated); coherencia pedido <-> líneas <-> proveedor.
--
-- Idempotente: seguro de re-ejecutar.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. Pedido -> proveedor: índice para consultas por proveedor.
--    La columna YA existe (0007) como UUID nullable FK ON DELETE RESTRICT.
--    No se fuerza NOT NULL para no romper pedidos históricos; la coherencia se
--    garantiza con el trigger de la sección 4.
-- ---------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS ix_pedidos_proveedor_fecha
    ON pedidos (proveedor_id, fecha_pedido DESC)
    WHERE borrado = FALSE;

COMMENT ON COLUMN pedidos.proveedor_id IS
    'Proveedor del pedido, congelado al crearlo (RPC crear_pedido). NULL solo en pedidos históricos anteriores a 0007.';

-- ---------------------------------------------------------------------------
-- 2. Catálogo genérico: unidad de venta y cantidad mínima por producto.
-- ---------------------------------------------------------------------------
ALTER TABLE productos
    ADD COLUMN IF NOT EXISTS unidad_etiqueta TEXT NOT NULL DEFAULT 'ud';

ALTER TABLE productos
    ADD COLUMN IF NOT EXISTS cantidad_minima INTEGER NOT NULL DEFAULT 1;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conname = 'chk_productos_cantidad_minima'
          AND conrelid = 'public.productos'::regclass
    ) THEN
        ALTER TABLE productos
            ADD CONSTRAINT chk_productos_cantidad_minima CHECK (cantidad_minima >= 1);
    END IF;
END $$;

COMMENT ON COLUMN productos.unidad_etiqueta IS
    'Etiqueta de la unidad de venta mostrada al cliente (ud, kg, saco, palet...).';
COMMENT ON COLUMN productos.cantidad_minima IS
    'Cantidad mínima pedible de este producto (>= 1). El carrito debe respetarla.';

-- ---------------------------------------------------------------------------
-- 3. Catálogo genérico: proveedor "solo catálogo" (equivalente a
--    is_catalog_only). Si es TRUE, sus productos se muestran pero no se puede
--    crear pedido con ese proveedor.
-- ---------------------------------------------------------------------------
ALTER TABLE proveedores
    ADD COLUMN IF NOT EXISTS solo_catalogo BOOLEAN NOT NULL DEFAULT FALSE;

COMMENT ON COLUMN proveedores.solo_catalogo IS
    'TRUE = el proveedor solo se muestra en catálogo; no admite pedidos.';

CREATE INDEX IF NOT EXISTS ix_proveedores_solo_catalogo
    ON proveedores (solo_catalogo)
    WHERE borrado = FALSE;

-- 3.b Logotipo real del proveedor (opcional). Cuando se enseña la cabecera del
-- catálogo de un proveedor, su logo vende mejor que el icono genérico.
ALTER TABLE proveedores
    ADD COLUMN IF NOT EXISTS logo_url TEXT;

COMMENT ON COLUMN proveedores.logo_url IS
    'URL del logotipo del proveedor (opcional). Si es NULL se usa icono + color.';

-- ---------------------------------------------------------------------------
-- 4. Coherencia: la línea debe pertenecer al proveedor congelado del pedido.
--    (Hoy lo valida crear_pedido; el trigger protege ante escrituras futuras
--    por RPC o mantenimiento manual.)
--
--    NOTA DE DISEÑO: se compara DIRECTAMENTE el proveedor del producto de la
--    línea contra pedidos.proveedor_id. Contar proveedores distintos del pedido
--    sería un bug: si el pedido es del proveedor A y TODAS las líneas son del
--    proveedor B, el count da 1 y pasaría. Además esta comparación es O(1).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_validar_proveedor_pedido()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_proveedor_pedido UUID;
    v_proveedor_producto UUID;
BEGIN
    SELECT proveedor_id INTO v_proveedor_pedido
    FROM pedidos
    WHERE id = NEW.pedido_id;

    -- Pedido histórico sin proveedor congelado (NULL): no se puede validar.
    IF v_proveedor_pedido IS NULL THEN
        RETURN NEW;
    END IF;

    SELECT proveedor_id INTO v_proveedor_producto
    FROM productos
    WHERE id = NEW.producto_id;

    -- Producto sin proveedor asignado: no hay nada que comparar.
    IF v_proveedor_producto IS NULL THEN
        RETURN NEW;
    END IF;

    IF v_proveedor_producto <> v_proveedor_pedido THEN
        RAISE EXCEPTION
            'El producto % pertenece a otro proveedor distinto al del pedido %',
            NEW.producto_id, NEW.pedido_id;
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_pedido_lineas_proveedor ON pedido_lineas;
CREATE TRIGGER trg_pedido_lineas_proveedor
AFTER INSERT OR UPDATE OF producto_id ON pedido_lineas
FOR EACH ROW EXECUTE FUNCTION fn_validar_proveedor_pedido();

-- ---------------------------------------------------------------------------
-- 5. Endurecimiento de RLS / escrituras.
--
--    Estado actual (0002): pedidos, pedido_lineas y pedido_historial_estados
--    tienen SOLO política SELECT; no hay política de INSERT/UPDATE/DELETE, por
--    lo que RLS ya deniega escrituras directas y todo va por RPC SECURITY
--    DEFINER. Aquí lo hacemos explícito (defensa en profundidad) y revocamos
--    también a nivel de GRANT.
-- ---------------------------------------------------------------------------
REVOKE INSERT, UPDATE, DELETE ON pedidos FROM anon, authenticated;
REVOKE INSERT, UPDATE, DELETE ON pedido_lineas FROM anon, authenticated;
REVOKE INSERT, UPDATE, DELETE ON pedido_historial_estados FROM anon, authenticated;

-- El anónimo no necesita leer tablas sensibles: solo ve catálogo por RPC.
REVOKE SELECT ON usuarios FROM anon;
REVOKE SELECT ON proveedores FROM anon;
REVOKE SELECT ON comercial_proveedor FROM anon;

-- usuarios: solo mi perfil, mis clientes (si soy comercial) o admin.
-- (Se recrea la política para dejar el criterio explícito e idempotente.)
DROP POLICY IF EXISTS pol_usuarios_select ON usuarios;
CREATE POLICY pol_usuarios_select ON usuarios
    FOR SELECT
    USING (
        fn_es_admin()
        OR id = auth.uid()
        OR (fn_es_comercial() AND id_comercial = auth.uid())
    );

-- pedido_lineas: lectura coherente con el pedido y solo si no está borrado.
DROP POLICY IF EXISTS pol_pedido_lineas_select ON pedido_lineas;
CREATE POLICY pol_pedido_lineas_select ON pedido_lineas
    FOR SELECT
    USING (
        borrado = FALSE
        AND (
            fn_es_admin()
            OR pedido_id IN (SELECT id FROM pedidos WHERE cliente_id = auth.uid() AND borrado = FALSE)
            OR (
                fn_es_comercial()
                AND pedido_id IN (SELECT id FROM pedidos WHERE comercial_id = auth.uid() AND borrado = FALSE)
            )
        )
    );

-- ---------------------------------------------------------------------------
-- 6. RPC de lectura para el catálogo "solo catálogo":
--    devuelve si un proveedor admite pedidos (útil para deshabilitar el carrito
--    en la UI sin exponer la tabla proveedores al anon).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_proveedor_admite_pedidos(p_proveedor UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT COALESCE(
        (SELECT NOT p.solo_catalogo AND p.activo AND NOT p.borrado
         FROM proveedores p
         WHERE p.id = p_proveedor),
        FALSE
    );
$$;

GRANT EXECUTE ON FUNCTION fn_proveedor_admite_pedidos(UUID) TO anon, authenticated;

COMMENT ON FUNCTION fn_proveedor_admite_pedidos(UUID) IS
    'TRUE si el proveedor admite pedidos (existe, activo y no es solo_catalogo).';
