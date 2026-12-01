-- ============================================================================
-- Brasa y Verde (estufas) - ESQUEMA COMPLETO (literal, en orden de aplicacion)
-- Generado concatenando supabase/migrations/*.sql (0001..0030).
-- Uso: psql -f AUDITORIA_SCHEMA.sql (Postgres 17; requiere esquema auth de Supabase)
-- Nota: los datos NO van incluidos (seed en supabase/seed.sql).
-- ============================================================================

-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0001_init_schema.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0001: Esquema base — catálogo, clientes, comerciales, descuentos y pedidos
-- Adaptación para Supabase de docs/schema05.sql (v0.5).
--
-- Cambios respecto al original:
--   * Sin BEGIN/COMMIT: Supabase ejecuta cada migración en una transacción.
--   * usuarios.id referencia auth.users(id); eliminado password_hash (GoTrue
--     gestiona credenciales). El trigger que crea la fila de usuarios está en
--     la migración 0002 (depende de auth y de las políticas).
--   * fn_app_user_id() ahora devuelve auth.uid() (JWT de Supabase) en lugar de
--     leer el GUC app.user_id. El resto del código (historial, auditoría) no
--     cambia.
--
-- Convenciones (heredadas del original):
--   * borrado lógico: borrado, deleted_at, deleted_by
--   * precios NUMERIC, nunca FLOAT
--   * precios del catálogo SIN IVA; el IVA se aplica en la línea del pedido
--   * importes/precios históricos copiados a las líneas del pedido
--   * fecha_fin es EXCLUSIVA: un precio deja de aplicarse en esa fecha
--   * "hoy" se calcula en Europe/Madrid (fn_hoy)
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS btree_gist;
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ---------------------------------------------------------------------------
-- Funciones auxiliares genéricas
-- ---------------------------------------------------------------------------

-- Fecha de negocio. Evita depender de la zona horaria del servidor o de la sesión.
CREATE OR REPLACE FUNCTION fn_hoy()
RETURNS DATE
LANGUAGE sql
STABLE
AS $$
    SELECT (now() AT TIME ZONE 'Europe/Madrid')::date;
$$;

-- Usuario autenticado. En Supabase, la identidad viaja en el JWT y se expone
-- con auth.uid(). El nombre se conserva para no tocar el resto del esquema.
CREATE OR REPLACE FUNCTION fn_app_user_id()
RETURNS UUID
LANGUAGE sql
STABLE
AS $$
    SELECT auth.uid();
$$;

-- Mantiene updated_at en cada UPDATE.
CREATE OR REPLACE FUNCTION fn_set_updated_at()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;

-- Bloquea UPDATE/DELETE/TRUNCATE en tablas de solo inserción.
CREATE OR REPLACE FUNCTION fn_bloquear_modificacion()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'La tabla % es de solo inserción (operación % no permitida)', TG_TABLE_NAME, TG_OP;
END;
$$;

-- ---------------------------------------------------------------------------
-- Tipos
-- ---------------------------------------------------------------------------

CREATE TYPE rol_usuario AS ENUM ('cliente', 'comercial', 'admin');
CREATE TYPE tipo_dato_caracteristica AS ENUM ('texto', 'numero', 'booleano');
CREATE TYPE tipo_recurso AS ENUM ('imagen', 'plano', 'ficha_tecnica', 'icono_svg', 'documento', 'video', 'otro');
CREATE TYPE estado_pedido AS ENUM (
    'solicitado',
    'confirmado',
    'en_preparacion',
    'completado',
    'cancelado'
);
CREATE TYPE tipo_cliente AS ENUM ('particular', 'empresa');

-- ---------------------------------------------------------------------------
-- Usuarios: perfil de negocio asociado a la identidad de auth.users.
-- Clientes, comerciales y administradores.
-- ---------------------------------------------------------------------------
CREATE TABLE usuarios (
    id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE RESTRICT,
    nombre VARCHAR(120) NOT NULL,
    apellidos VARCHAR(160),
    email VARCHAR(320) NOT NULL,
    telefono VARCHAR(40),
    rol rol_usuario NOT NULL DEFAULT 'cliente',
    tipo_cliente tipo_cliente,
    razon_social VARCHAR(240),
    nif_cif VARCHAR(30),
    direccion_facturacion VARCHAR(240),
    codigo_postal_facturacion VARCHAR(20),
    ciudad_facturacion VARCHAR(120),
    provincia_facturacion VARCHAR(120),
    pais_facturacion CHAR(2) NOT NULL DEFAULT 'ES',
    id_comercial UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    descuento_porcentaje NUMERIC(5,2) NOT NULL DEFAULT 0.00
        CHECK (descuento_porcentaje >= 0 AND descuento_porcentaje <= 100),
    activo BOOLEAN NOT NULL DEFAULT TRUE,
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    deleted_by UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    CONSTRAINT chk_usuario_comercial
        CHECK (
            (rol = 'cliente' AND (id_comercial IS NULL OR id_comercial <> id))
            OR (rol IN ('comercial', 'admin') AND id_comercial IS NULL)
        ),
    CONSTRAINT chk_usuario_tipo_cliente
        CHECK (
            (rol = 'cliente' AND tipo_cliente IS NOT NULL)
            OR (rol IN ('comercial', 'admin') AND tipo_cliente IS NULL)
        ),
    -- Solo un cliente con comercial asignado puede tener descuento individual.
    CONSTRAINT chk_usuario_descuento
        CHECK (descuento_porcentaje = 0 OR (rol = 'cliente' AND id_comercial IS NOT NULL)),
    -- Las empresas necesitan razón social y NIF/CIF.
    CONSTRAINT chk_usuario_empresa_datos_fiscales
        CHECK (
            tipo_cliente IS DISTINCT FROM 'empresa'
            OR (NULLIF(btrim(razon_social), '') IS NOT NULL AND NULLIF(btrim(nif_cif), '') IS NOT NULL)
        ),
    CONSTRAINT chk_usuario_borrado
        CHECK ((borrado = FALSE AND deleted_at IS NULL) OR (borrado = TRUE AND deleted_at IS NOT NULL))
);

CREATE UNIQUE INDEX uq_usuarios_email_activo
    ON usuarios (lower(email))
    WHERE borrado = FALSE;
CREATE INDEX ix_usuarios_comercial
    ON usuarios (id_comercial)
    WHERE borrado = FALSE;
CREATE INDEX ix_usuarios_rol_activo
    ON usuarios (rol, activo)
    WHERE borrado = FALSE;

-- Valida que id_comercial apunte a un comercial activo y protege a los comerciales con clientes.
CREATE OR REPLACE FUNCTION fn_usuario_validar_comercial()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.id_comercial IS NOT NULL
       AND (TG_OP = 'INSERT' OR NEW.id_comercial IS DISTINCT FROM OLD.id_comercial) THEN
        IF NOT EXISTS (
            SELECT 1 FROM usuarios
            WHERE id = NEW.id_comercial
              AND rol = 'comercial'
              AND activo = TRUE
              AND borrado = FALSE
        ) THEN
            RAISE EXCEPTION 'id_comercial % no corresponde a un comercial activo', NEW.id_comercial;
        END IF;
    END IF;

    IF TG_OP = 'UPDATE' AND OLD.rol = 'comercial'
       AND (NEW.rol <> 'comercial' OR (NEW.borrado AND NOT OLD.borrado)) THEN
        IF EXISTS (
            SELECT 1 FROM usuarios
            WHERE id_comercial = OLD.id AND borrado = FALSE
        ) THEN
            RAISE EXCEPTION 'El comercial % tiene clientes asignados; reasígnalos antes de cambiar su rol o borrarlo', OLD.id;
        END IF;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_usuarios_validar_comercial
BEFORE INSERT OR UPDATE ON usuarios
FOR EACH ROW EXECUTE FUNCTION fn_usuario_validar_comercial();

-- ---------------------------------------------------------------------------
-- Marcas y tipos genéricos de producto.
-- ---------------------------------------------------------------------------
CREATE TABLE marcas (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    nombre VARCHAR(160) NOT NULL,
    descripcion TEXT,
    activo BOOLEAN NOT NULL DEFAULT TRUE,
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    deleted_by UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    CONSTRAINT chk_marcas_borrado
        CHECK ((borrado = FALSE AND deleted_at IS NULL) OR (borrado = TRUE AND deleted_at IS NOT NULL))
);
CREATE UNIQUE INDEX uq_marcas_nombre_activo ON marcas (lower(nombre)) WHERE borrado = FALSE;

CREATE TABLE tipos_producto (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    nombre VARCHAR(100) NOT NULL,
    clave VARCHAR(80) NOT NULL,
    descripcion TEXT,
    activo BOOLEAN NOT NULL DEFAULT TRUE,
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    deleted_by UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    CONSTRAINT chk_tipos_producto_borrado
        CHECK ((borrado = FALSE AND deleted_at IS NULL) OR (borrado = TRUE AND deleted_at IS NOT NULL))
);
CREATE UNIQUE INDEX uq_tipos_producto_clave_activo ON tipos_producto (clave) WHERE borrado = FALSE;

-- ---------------------------------------------------------------------------
-- Recursos digitales: las URLs/rutas apuntan al almacenamiento de archivos.
-- ---------------------------------------------------------------------------
CREATE TABLE recursos (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    nombre VARCHAR(255) NOT NULL,
    tipo tipo_recurso NOT NULL,
    url TEXT NOT NULL,
    texto_alternativo VARCHAR(255),
    mime_type VARCHAR(120),
    tamano_bytes BIGINT CHECK (tamano_bytes IS NULL OR tamano_bytes >= 0),
    metadata JSONB NOT NULL DEFAULT '{}'::jsonb,
    activo BOOLEAN NOT NULL DEFAULT TRUE,
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    deleted_by UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    CONSTRAINT chk_recursos_borrado
        CHECK ((borrado = FALSE AND deleted_at IS NULL) OR (borrado = TRUE AND deleted_at IS NOT NULL))
);
CREATE INDEX ix_recursos_tipo ON recursos (tipo) WHERE borrado = FALSE;

-- ---------------------------------------------------------------------------
-- Catálogo central: estufas, velas, cerillas, accesorios, jardín, etc.
-- SUPUESTO MVP: "activo = TRUE" es el estado "publicado" (el PRD menciona un
-- estado de publicación; el esquema v0.5 no tiene columna propia para ello).
-- ---------------------------------------------------------------------------
CREATE TABLE productos (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    referencia VARCHAR(100) NOT NULL,
    nombre VARCHAR(240) NOT NULL,
    slug VARCHAR(260),
    descripcion TEXT,
    tipo_producto_id UUID NOT NULL REFERENCES tipos_producto(id) ON DELETE RESTRICT,
    marca_id UUID REFERENCES marcas(id) ON DELETE RESTRICT,
    -- Se admite A+++ ... G porque algunas familias (p. ej. calefactores locales) usan escalas
    -- con "+". Ajustar a las escalas reales de los productos del catálogo.
    etiqueta_energetica VARCHAR(20)
        CHECK (etiqueta_energetica IS NULL OR etiqueta_energetica ~ '^(A\+{0,3}|[B-G])$'),
    imagen_principal_id UUID REFERENCES recursos(id) ON DELETE RESTRICT,
    imagen_plano_id UUID REFERENCES recursos(id) ON DELETE RESTRICT,
    destacado BOOLEAN NOT NULL DEFAULT FALSE,
    activo BOOLEAN NOT NULL DEFAULT TRUE,
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    deleted_by UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    CONSTRAINT chk_productos_borrado
        CHECK ((borrado = FALSE AND deleted_at IS NULL) OR (borrado = TRUE AND deleted_at IS NOT NULL))
);
CREATE UNIQUE INDEX uq_productos_referencia_activa ON productos (lower(referencia)) WHERE borrado = FALSE;
CREATE UNIQUE INDEX uq_productos_slug_activo ON productos (slug) WHERE slug IS NOT NULL AND borrado = FALSE;
CREATE INDEX ix_productos_tipo ON productos (tipo_producto_id) WHERE borrado = FALSE AND activo = TRUE;
CREATE INDEX ix_productos_marca ON productos (marca_id) WHERE borrado = FALSE AND activo = TRUE;
CREATE INDEX ix_productos_nombre_trgm
    ON productos USING gin (lower(nombre) gin_trgm_ops)
    WHERE borrado = FALSE AND activo = TRUE;

-- Comprueba que la imagen principal sea una imagen y el plano sea un plano (o imagen).
CREATE OR REPLACE FUNCTION fn_producto_validar_recursos()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.imagen_principal_id IS NOT NULL THEN
        IF NOT EXISTS (SELECT 1 FROM recursos WHERE id = NEW.imagen_principal_id AND tipo = 'imagen') THEN
            RAISE EXCEPTION 'imagen_principal_id debe apuntar a un recurso de tipo imagen';
        END IF;
    END IF;
    IF NEW.imagen_plano_id IS NOT NULL THEN
        IF NOT EXISTS (SELECT 1 FROM recursos WHERE id = NEW.imagen_plano_id AND tipo IN ('plano', 'imagen')) THEN
            RAISE EXCEPTION 'imagen_plano_id debe apuntar a un recurso de tipo plano o imagen';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_productos_validar_recursos
BEFORE INSERT OR UPDATE OF imagen_principal_id, imagen_plano_id ON productos
FOR EACH ROW EXECUTE FUNCTION fn_producto_validar_recursos();

-- ---------------------------------------------------------------------------
-- Categorías flexibles agrupadas por dimensión: combustible, instalación, construcción, etc.
-- ---------------------------------------------------------------------------
CREATE TABLE categorias (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    nombre VARCHAR(120) NOT NULL,
    clave VARCHAR(100) NOT NULL,
    grupo VARCHAR(100) NOT NULL,
    descripcion TEXT,
    orden INTEGER NOT NULL DEFAULT 0,
    activo BOOLEAN NOT NULL DEFAULT TRUE,
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    deleted_by UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    CONSTRAINT chk_categorias_borrado
        CHECK ((borrado = FALSE AND deleted_at IS NULL) OR (borrado = TRUE AND deleted_at IS NOT NULL))
);
CREATE UNIQUE INDEX uq_categorias_clave_activa ON categorias (clave) WHERE borrado = FALSE;
CREATE INDEX ix_categorias_grupo ON categorias (grupo, orden) WHERE borrado = FALSE AND activo = TRUE;

CREATE TABLE producto_categoria (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    producto_id UUID NOT NULL REFERENCES productos(id) ON DELETE RESTRICT,
    categoria_id UUID NOT NULL REFERENCES categorias(id) ON DELETE RESTRICT,
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    deleted_by UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    CONSTRAINT chk_producto_categoria_borrado
        CHECK ((borrado = FALSE AND deleted_at IS NULL) OR (borrado = TRUE AND deleted_at IS NOT NULL))
);
CREATE UNIQUE INDEX uq_producto_categoria_activa
    ON producto_categoria (producto_id, categoria_id) WHERE borrado = FALSE;
CREATE INDEX ix_producto_categoria_categoria ON producto_categoria (categoria_id) WHERE borrado = FALSE;

-- ---------------------------------------------------------------------------
-- Diccionario de características: técnicas (potencia, peso...) y prestaciones (autolimpieza...).
-- ---------------------------------------------------------------------------
CREATE TABLE caracteristicas (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    nombre VARCHAR(180) NOT NULL,
    clave VARCHAR(140) NOT NULL,
    tipo_dato tipo_dato_caracteristica NOT NULL,
    unidad VARCHAR(40),
    grupo VARCHAR(100) NOT NULL DEFAULT 'Datos técnicos',
    descripcion TEXT,
    icono_recurso_id UUID REFERENCES recursos(id) ON DELETE RESTRICT,
    orden INTEGER NOT NULL DEFAULT 0,
    activo BOOLEAN NOT NULL DEFAULT TRUE,
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    deleted_by UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    CONSTRAINT chk_caracteristicas_borrado
        CHECK ((borrado = FALSE AND deleted_at IS NULL) OR (borrado = TRUE AND deleted_at IS NOT NULL))
);
CREATE UNIQUE INDEX uq_caracteristicas_clave_activa ON caracteristicas (clave) WHERE borrado = FALSE;
CREATE INDEX ix_caracteristicas_grupo ON caracteristicas (grupo, orden) WHERE borrado = FALSE AND activo = TRUE;

CREATE TABLE producto_caracteristica (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    producto_id UUID NOT NULL REFERENCES productos(id) ON DELETE RESTRICT,
    caracteristica_id UUID NOT NULL REFERENCES caracteristicas(id) ON DELETE RESTRICT,
    valor_texto TEXT,
    valor_numero NUMERIC(14,4),
    valor_booleano BOOLEAN,
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    deleted_by UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    CONSTRAINT chk_producto_caracteristica_un_valor
        CHECK (num_nonnulls(valor_texto, valor_numero, valor_booleano) = 1),
    CONSTRAINT chk_producto_caracteristica_borrado
        CHECK ((borrado = FALSE AND deleted_at IS NULL) OR (borrado = TRUE AND deleted_at IS NOT NULL))
);
CREATE UNIQUE INDEX uq_producto_caracteristica_activa
    ON producto_caracteristica (producto_id, caracteristica_id) WHERE borrado = FALSE;
CREATE INDEX ix_producto_caracteristica_caracteristica
    ON producto_caracteristica (caracteristica_id) WHERE borrado = FALSE;
CREATE INDEX ix_producto_caracteristica_producto
    ON producto_caracteristica (producto_id) WHERE borrado = FALSE;

-- El valor guardado debe corresponder al tipo_dato declarado en el diccionario.
CREATE OR REPLACE FUNCTION fn_producto_caracteristica_validar_tipo()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_tipo tipo_dato_caracteristica;
BEGIN
    SELECT tipo_dato INTO v_tipo FROM caracteristicas WHERE id = NEW.caracteristica_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'No existe la característica %', NEW.caracteristica_id;
    END IF;

    IF (v_tipo = 'texto'    AND NEW.valor_texto    IS NULL)
    OR (v_tipo = 'numero'   AND NEW.valor_numero   IS NULL)
    OR (v_tipo = 'booleano' AND NEW.valor_booleano IS NULL) THEN
        RAISE EXCEPTION 'La característica % es de tipo % y el valor informado no coincide',
            NEW.caracteristica_id, v_tipo;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_producto_caracteristica_validar_tipo
BEFORE INSERT OR UPDATE ON producto_caracteristica
FOR EACH ROW EXECUTE FUNCTION fn_producto_caracteristica_validar_tipo();

-- No permitir cambiar tipo_dato de una característica que ya tiene valores.
CREATE OR REPLACE FUNCTION fn_caracteristica_proteger_tipo()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.tipo_dato IS DISTINCT FROM OLD.tipo_dato
       AND EXISTS (
            SELECT 1 FROM producto_caracteristica
            WHERE caracteristica_id = OLD.id AND borrado = FALSE
       ) THEN
        RAISE EXCEPTION 'No se puede cambiar tipo_dato de la característica % porque ya tiene valores', OLD.id;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_caracteristicas_proteger_tipo
BEFORE UPDATE OF tipo_dato ON caracteristicas
FOR EACH ROW EXECUTE FUNCTION fn_caracteristica_proteger_tipo();

-- Qué características aplican a qué tipos de producto/categorías (opcional para el MVP).
CREATE TABLE caracteristica_tipo_producto (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    caracteristica_id UUID NOT NULL REFERENCES caracteristicas(id) ON DELETE RESTRICT,
    tipo_producto_id UUID NOT NULL REFERENCES tipos_producto(id) ON DELETE RESTRICT,
    obligatoria BOOLEAN NOT NULL DEFAULT FALSE,
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    deleted_by UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    CONSTRAINT chk_caracteristica_tipo_producto_borrado
        CHECK ((borrado = FALSE AND deleted_at IS NULL) OR (borrado = TRUE AND deleted_at IS NOT NULL))
);
CREATE UNIQUE INDEX uq_caracteristica_tipo_producto_activa
    ON caracteristica_tipo_producto (caracteristica_id, tipo_producto_id) WHERE borrado = FALSE;

-- ---------------------------------------------------------------------------
-- Galería y documentos por producto.
-- ---------------------------------------------------------------------------
CREATE TABLE producto_recurso (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    producto_id UUID NOT NULL REFERENCES productos(id) ON DELETE RESTRICT,
    recurso_id UUID NOT NULL REFERENCES recursos(id) ON DELETE RESTRICT,
    tipo_en_producto VARCHAR(50) NOT NULL DEFAULT 'galeria'
        CHECK (tipo_en_producto IN ('galeria', 'principal', 'plano', 'ficha_tecnica', 'documento', 'video', 'otro')),
    orden INTEGER NOT NULL DEFAULT 0,
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    deleted_by UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    CONSTRAINT chk_producto_recurso_borrado
        CHECK ((borrado = FALSE AND deleted_at IS NULL) OR (borrado = TRUE AND deleted_at IS NOT NULL))
);
CREATE UNIQUE INDEX uq_producto_recurso_activo
    ON producto_recurso (producto_id, recurso_id, tipo_en_producto) WHERE borrado = FALSE;
CREATE INDEX ix_producto_recurso_producto ON producto_recurso (producto_id, orden) WHERE borrado = FALSE;

-- ---------------------------------------------------------------------------
-- Histórico de precios comunes del catálogo (SIN IVA).
-- ---------------------------------------------------------------------------
CREATE TABLE producto_precios (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    producto_id UUID NOT NULL REFERENCES productos(id) ON DELETE RESTRICT,
    precio NUMERIC(12,2) NOT NULL CHECK (precio >= 0),
    -- Solo EUR por ahora. Para multimoneda, eliminar este CHECK y modelar el cambio.
    moneda CHAR(3) NOT NULL DEFAULT 'EUR' CHECK (moneda = 'EUR'),
    fecha_inicio DATE NOT NULL DEFAULT fn_hoy(),
    fecha_fin DATE,
    creado_por UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    deleted_by UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    CONSTRAINT chk_precio_fechas CHECK (fecha_fin IS NULL OR fecha_fin > fecha_inicio),
    CONSTRAINT chk_producto_precios_borrado
        CHECK ((borrado = FALSE AND deleted_at IS NULL) OR (borrado = TRUE AND deleted_at IS NOT NULL)),
    CONSTRAINT ex_producto_precios_periodos
        EXCLUDE USING gist (
            producto_id WITH =,
            daterange(fecha_inicio, fecha_fin, '[)') WITH &&
        ) WHERE (borrado = FALSE)
);
CREATE INDEX ix_producto_precios_producto_fecha
    ON producto_precios (producto_id, fecha_inicio DESC) WHERE borrado = FALSE;
COMMENT ON COLUMN producto_precios.precio IS 'Precio de catálogo SIN IVA.';

-- ---------------------------------------------------------------------------
-- Descuentos excepcionales por producto para un cliente.
-- Una fila con descuento 0 es válida y SUSTITUYE al descuento general del cliente
-- para ese producto (es la forma de excluir un producto del descuento general).
-- ---------------------------------------------------------------------------
CREATE TABLE descuentos_cliente_producto (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    cliente_id UUID NOT NULL REFERENCES usuarios(id) ON DELETE RESTRICT,
    producto_id UUID NOT NULL REFERENCES productos(id) ON DELETE RESTRICT,
    descuento_porcentaje NUMERIC(5,2) NOT NULL
        CHECK (descuento_porcentaje >= 0 AND descuento_porcentaje <= 100),
    fecha_inicio DATE NOT NULL DEFAULT fn_hoy(),
    fecha_fin DATE,
    creado_por UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    deleted_by UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    CONSTRAINT chk_descuento_producto_fechas CHECK (fecha_fin IS NULL OR fecha_fin > fecha_inicio),
    CONSTRAINT chk_descuento_cliente_producto_borrado
        CHECK ((borrado = FALSE AND deleted_at IS NULL) OR (borrado = TRUE AND deleted_at IS NOT NULL)),
    CONSTRAINT ex_descuento_cliente_producto_periodos
        EXCLUDE USING gist (
            cliente_id WITH =,
            producto_id WITH =,
            daterange(fecha_inicio, fecha_fin, '[)') WITH &&
        ) WHERE (borrado = FALSE)
);
CREATE INDEX ix_descuentos_cliente_producto_cliente
    ON descuentos_cliente_producto (cliente_id, producto_id) WHERE borrado = FALSE;

-- El destinatario debe ser un cliente con comercial asignado (los clientes sin comercial
-- solo pueden beneficiarse de promociones de tienda).
CREATE OR REPLACE FUNCTION fn_descuento_cliente_validar()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM usuarios
        WHERE id = NEW.cliente_id
          AND rol = 'cliente'
          AND id_comercial IS NOT NULL
          AND borrado = FALSE
    ) THEN
        RAISE EXCEPTION 'cliente_id % debe ser un cliente activo con comercial asignado', NEW.cliente_id;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_descuentos_cliente_producto_validar
BEFORE INSERT OR UPDATE OF cliente_id ON descuentos_cliente_producto
FOR EACH ROW EXECUTE FUNCTION fn_descuento_cliente_validar();

-- ---------------------------------------------------------------------------
-- Promociones generales de tienda. Si coinciden varias condiciones elegibles,
-- la aplicación selecciona el porcentaje más alto; nunca se acumulan.
-- ---------------------------------------------------------------------------
CREATE TABLE promociones_tienda (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    nombre VARCHAR(180) NOT NULL,
    descripcion TEXT,
    descuento_porcentaje NUMERIC(5,2) NOT NULL
        CHECK (descuento_porcentaje > 0 AND descuento_porcentaje <= 100),
    fecha_inicio DATE NOT NULL DEFAULT fn_hoy(),
    fecha_fin DATE,
    activa BOOLEAN NOT NULL DEFAULT TRUE,
    creado_por UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    deleted_by UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    CONSTRAINT chk_promocion_fechas CHECK (fecha_fin IS NULL OR fecha_fin > fecha_inicio),
    CONSTRAINT chk_promociones_tienda_borrado
        CHECK ((borrado = FALSE AND deleted_at IS NULL) OR (borrado = TRUE AND deleted_at IS NOT NULL))
);
CREATE INDEX ix_promociones_tienda_vigencia
    ON promociones_tienda (fecha_inicio, fecha_fin)
    WHERE borrado = FALSE AND activa = TRUE;

-- ---------------------------------------------------------------------------
-- Pedidos: cliente comprador, persona que lo registró y comercial responsable son roles distintos.
-- ---------------------------------------------------------------------------
CREATE TABLE pedidos (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    numero_pedido BIGINT GENERATED ALWAYS AS IDENTITY UNIQUE,
    cliente_id UUID NOT NULL REFERENCES usuarios(id) ON DELETE RESTRICT,
    creado_por UUID NOT NULL REFERENCES usuarios(id) ON DELETE RESTRICT,
    comercial_id UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    estado estado_pedido NOT NULL DEFAULT 'solicitado',
    fecha_pedido TIMESTAMPTZ NOT NULL DEFAULT now(),
    observaciones TEXT,
    -- Solo EUR por ahora.
    moneda CHAR(3) NOT NULL DEFAULT 'EUR' CHECK (moneda = 'EUR'),
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    deleted_by UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    CONSTRAINT chk_pedidos_borrado
        CHECK ((borrado = FALSE AND deleted_at IS NULL) OR (borrado = TRUE AND deleted_at IS NOT NULL))
);
CREATE INDEX ix_pedidos_cliente_fecha ON pedidos (cliente_id, fecha_pedido DESC) WHERE borrado = FALSE;
CREATE INDEX ix_pedidos_comercial_fecha ON pedidos (comercial_id, fecha_pedido DESC) WHERE borrado = FALSE;
CREATE INDEX ix_pedidos_estado_fecha ON pedidos (estado, fecha_pedido DESC) WHERE borrado = FALSE;

CREATE TABLE pedido_lineas (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    pedido_id UUID NOT NULL REFERENCES pedidos(id) ON DELETE RESTRICT,
    producto_id UUID NOT NULL REFERENCES productos(id) ON DELETE RESTRICT,
    referencia_producto VARCHAR(100) NOT NULL,
    nombre_producto VARCHAR(240) NOT NULL,
    cantidad INTEGER NOT NULL CHECK (cantidad > 0),
    precio_unitario NUMERIC(12,2) NOT NULL CHECK (precio_unitario >= 0),
    descuento_porcentaje NUMERIC(5,2) NOT NULL DEFAULT 0
        CHECK (descuento_porcentaje >= 0 AND descuento_porcentaje <= 100),
    descuento_origen VARCHAR(30) NOT NULL DEFAULT 'ninguno'
        CHECK (descuento_origen IN ('ninguno', 'cliente_general', 'cliente_producto', 'promocion_tienda', 'ajuste_comercial')),
    descuento_importe NUMERIC(14,2) NOT NULL DEFAULT 0
        CHECK (descuento_importe >= 0),
    iva_porcentaje NUMERIC(5,2) NOT NULL
        CHECK (iva_porcentaje >= 0 AND iva_porcentaje <= 100),
    -- Importes fiscales calculados y guardados como instantánea del pedido.
    base_imponible NUMERIC(14,2) NOT NULL CHECK (base_imponible >= 0),
    cuota_iva NUMERIC(14,2) NOT NULL CHECK (cuota_iva >= 0),
    total_linea NUMERIC(14,2) NOT NULL CHECK (total_linea >= 0),
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    deleted_by UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    CONSTRAINT chk_pedido_lineas_borrado
        CHECK ((borrado = FALSE AND deleted_at IS NULL) OR (borrado = TRUE AND deleted_at IS NOT NULL)),
    -- Coherencia de importes (no impone la política de redondeo, solo la suma).
    CONSTRAINT chk_pedido_lineas_total
        CHECK (total_linea = base_imponible + cuota_iva),
    -- origen 'ninguno' <=> porcentaje 0; sin porcentaje no puede haber importe de descuento.
    CONSTRAINT chk_pedido_lineas_descuento_coherente
        CHECK (
            (descuento_origen = 'ninguno') = (descuento_porcentaje = 0)
            AND (descuento_porcentaje > 0 OR descuento_importe = 0)
        ),
    CONSTRAINT chk_pedido_lineas_descuento_max
        CHECK (descuento_importe <= cantidad * precio_unitario)
);
CREATE INDEX ix_pedido_lineas_pedido ON pedido_lineas (pedido_id) WHERE borrado = FALSE;
CREATE INDEX ix_pedido_lineas_producto ON pedido_lineas (producto_id) WHERE borrado = FALSE;

-- Historial de estados: tabla de solo inserción, rellenada automáticamente por trigger.
CREATE TABLE pedido_historial_estados (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    pedido_id UUID NOT NULL REFERENCES pedidos(id) ON DELETE RESTRICT,
    estado_anterior estado_pedido,
    estado_nuevo estado_pedido NOT NULL,
    cambiado_por UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    fecha_cambio TIMESTAMPTZ NOT NULL DEFAULT now(),
    nota TEXT
);
CREATE INDEX ix_pedido_historial_pedido_fecha
    ON pedido_historial_estados (pedido_id, fecha_cambio DESC);

-- ---------------------------------------------------------------------------
-- Validación de pedidos: roles, estado inicial, transiciones permitidas e inmutabilidad.
-- Transiciones permitidas:
--   solicitado -> confirmado | cancelado
--   confirmado -> en_preparacion | cancelado
--   en_preparacion -> completado | cancelado
--   completado y cancelado son estados finales.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_pedido_validar()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_ok BOOLEAN;
BEGIN
    -- Roles
    IF TG_OP = 'INSERT' OR NEW.cliente_id IS DISTINCT FROM OLD.cliente_id THEN
        IF NOT EXISTS (
            SELECT 1 FROM usuarios WHERE id = NEW.cliente_id AND rol = 'cliente' AND borrado = FALSE
        ) THEN
            RAISE EXCEPTION 'cliente_id % no corresponde a un cliente activo', NEW.cliente_id;
        END IF;
    END IF;

    IF NEW.comercial_id IS NOT NULL
       AND (TG_OP = 'INSERT' OR NEW.comercial_id IS DISTINCT FROM OLD.comercial_id) THEN
        IF NOT EXISTS (
            SELECT 1 FROM usuarios WHERE id = NEW.comercial_id AND rol = 'comercial' AND borrado = FALSE
        ) THEN
            RAISE EXCEPTION 'comercial_id % no corresponde a un comercial', NEW.comercial_id;
        END IF;
    END IF;

    IF TG_OP = 'INSERT' OR NEW.creado_por IS DISTINCT FROM OLD.creado_por THEN
        IF NOT EXISTS (
            SELECT 1 FROM usuarios WHERE id = NEW.creado_por AND activo = TRUE AND borrado = FALSE
        ) THEN
            RAISE EXCEPTION 'creado_por % no corresponde a un usuario activo', NEW.creado_por;
        END IF;
    END IF;

    IF TG_OP = 'INSERT' THEN
        IF NEW.estado <> 'solicitado' THEN
            RAISE EXCEPTION 'Un pedido nuevo debe crearse en estado solicitado';
        END IF;
        RETURN NEW;
    END IF;

    -- UPDATE: transiciones de estado
    IF NEW.estado IS DISTINCT FROM OLD.estado THEN
        v_ok := CASE OLD.estado
            WHEN 'solicitado'     THEN NEW.estado IN ('confirmado', 'cancelado')
            WHEN 'confirmado'     THEN NEW.estado IN ('en_preparacion', 'cancelado')
            WHEN 'en_preparacion' THEN NEW.estado IN ('completado', 'cancelado')
            ELSE FALSE
        END;
        IF NOT v_ok THEN
            RAISE EXCEPTION 'Transición de estado no permitida: % -> %', OLD.estado, NEW.estado;
        END IF;
    END IF;

    -- Fuera de "solicitado", el cliente y la moneda quedan fijos.
    IF OLD.estado <> 'solicitado'
       AND (NEW.cliente_id IS DISTINCT FROM OLD.cliente_id
            OR NEW.moneda IS DISTINCT FROM OLD.moneda) THEN
        RAISE EXCEPTION 'No se puede cambiar el cliente ni la moneda de un pedido en estado %', OLD.estado;
    END IF;

    -- Un pedido confirmado, en preparación o completado no se borra lógicamente: se cancela.
    IF NEW.borrado AND NOT OLD.borrado AND OLD.estado NOT IN ('solicitado', 'cancelado') THEN
        RAISE EXCEPTION 'No se puede borrar lógicamente un pedido en estado %; cancélalo primero', OLD.estado;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_pedidos_validar
BEFORE INSERT OR UPDATE ON pedidos
FOR EACH ROW EXECUTE FUNCTION fn_pedido_validar();

-- Registro automático en el historial. Usa auth.uid() y, opcionalmente, app.nota_estado
-- (SET LOCAL app.nota_estado = '...') como nota del cambio.
CREATE OR REPLACE FUNCTION fn_pedido_registrar_historial()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        INSERT INTO pedido_historial_estados (pedido_id, estado_anterior, estado_nuevo, cambiado_por, nota)
        VALUES (NEW.id, NULL, NEW.estado, COALESCE(fn_app_user_id(), NEW.creado_por),
                NULLIF(current_setting('app.nota_estado', TRUE), ''));
    ELSIF NEW.estado IS DISTINCT FROM OLD.estado THEN
        INSERT INTO pedido_historial_estados (pedido_id, estado_anterior, estado_nuevo, cambiado_por, nota)
        VALUES (NEW.id, OLD.estado, NEW.estado, fn_app_user_id(),
                NULLIF(current_setting('app.nota_estado', TRUE), ''));
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER trg_pedidos_historial
AFTER INSERT OR UPDATE OF estado ON pedidos
FOR EACH ROW EXECUTE FUNCTION fn_pedido_registrar_historial();

-- ---------------------------------------------------------------------------
-- Protección en base de datos: las líneas solo se pueden crear/modificar/eliminar
-- mientras el pedido está solicitado. La aplicación debe aplicar permisos adicionales.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_pedido_linea_solo_solicitado()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_pedido_id UUID;
    v_estado estado_pedido;
BEGIN
    IF TG_OP = 'UPDATE' AND NEW.pedido_id IS DISTINCT FROM OLD.pedido_id THEN
        RAISE EXCEPTION 'No se puede cambiar el pedido de una línea; elimínala y créala en el pedido destino';
    END IF;

    v_pedido_id := CASE WHEN TG_OP = 'DELETE' THEN OLD.pedido_id ELSE NEW.pedido_id END;

    SELECT estado INTO v_estado
    FROM pedidos
    WHERE id = v_pedido_id AND borrado = FALSE
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'No existe el pedido activo %', v_pedido_id;
    END IF;

    IF v_estado <> 'solicitado' THEN
        RAISE EXCEPTION 'Las líneas solo pueden modificarse mientras el pedido está solicitado';
    END IF;

    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_pedido_linea_solo_solicitado
BEFORE INSERT OR UPDATE OR DELETE ON pedido_lineas
FOR EACH ROW EXECUTE FUNCTION fn_pedido_linea_solo_solicitado();

-- ---------------------------------------------------------------------------
-- Auditoría básica genérica para cambios relevantes (solo inserción).
-- ---------------------------------------------------------------------------
CREATE TABLE auditoria (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    tabla VARCHAR(100) NOT NULL,
    registro_id UUID NOT NULL,
    accion VARCHAR(30) NOT NULL,
    realizado_por UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    fecha TIMESTAMPTZ NOT NULL DEFAULT now(),
    datos_anteriores JSONB,
    datos_nuevos JSONB,
    ip INET
);
CREATE INDEX ix_auditoria_tabla_registro_fecha ON auditoria (tabla, registro_id, fecha DESC);
CREATE INDEX ix_auditoria_fecha ON auditoria (fecha DESC);

-- Auditoría automática de cambios en líneas de pedido (incluye ajustes comerciales).
CREATE OR REPLACE FUNCTION fn_auditar_pedido_linea()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_id UUID;
    v_accion VARCHAR(30);
    v_anterior JSONB;
    v_nuevo JSONB;
BEGIN
    IF TG_OP = 'INSERT' THEN
        v_id := NEW.id;
        v_accion := 'INSERT';
        v_anterior := NULL;
        v_nuevo := to_jsonb(NEW);
    ELSIF TG_OP = 'UPDATE' THEN
        v_id := NEW.id;
        v_accion := 'UPDATE';
        v_anterior := to_jsonb(OLD);
        v_nuevo := to_jsonb(NEW);
    ELSE
        v_id := OLD.id;
        v_accion := 'DELETE';
        v_anterior := to_jsonb(OLD);
        v_nuevo := NULL;
    END IF;

    INSERT INTO auditoria (tabla, registro_id, accion, realizado_por, datos_anteriores, datos_nuevos)
    VALUES ('pedido_lineas', v_id, v_accion, fn_app_user_id(), v_anterior, v_nuevo);

    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_auditar_pedido_linea
AFTER INSERT OR UPDATE OR DELETE ON pedido_lineas
FOR EACH ROW EXECUTE FUNCTION fn_auditar_pedido_linea();

-- Tablas de solo inserción: auditoria y pedido_historial_estados.
CREATE TRIGGER trg_auditoria_solo_insercion
BEFORE UPDATE OR DELETE ON auditoria
FOR EACH ROW EXECUTE FUNCTION fn_bloquear_modificacion();
CREATE TRIGGER trg_auditoria_no_truncate
BEFORE TRUNCATE ON auditoria
FOR EACH STATEMENT EXECUTE FUNCTION fn_bloquear_modificacion();

CREATE TRIGGER trg_pedido_historial_solo_insercion
BEFORE UPDATE OR DELETE ON pedido_historial_estados
FOR EACH ROW EXECUTE FUNCTION fn_bloquear_modificacion();
CREATE TRIGGER trg_pedido_historial_no_truncate
BEFORE TRUNCATE ON pedido_historial_estados
FOR EACH STATEMENT EXECUTE FUNCTION fn_bloquear_modificacion();

-- ---------------------------------------------------------------------------
-- Mantenimiento automático de updated_at en todas las tablas que lo tienen.
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    t TEXT;
BEGIN
    FOREACH t IN ARRAY ARRAY[
        'usuarios', 'marcas', 'tipos_producto', 'recursos', 'productos', 'categorias',
        'caracteristicas', 'producto_caracteristica', 'promociones_tienda', 'pedidos', 'pedido_lineas'
    ] LOOP
        EXECUTE format(
            'CREATE TRIGGER %I BEFORE UPDATE ON %I FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at()',
            'trg_' || t || '_updated_at', t
        );
    END LOOP;
END;
$$;

-- ---------------------------------------------------------------------------
-- Vistas (usan fn_hoy() en zona Europe/Madrid)
-- ---------------------------------------------------------------------------

-- Vista de productos con su precio vigente (precio SIN IVA).
-- La vista no filtra por cliente: el descuento se calcula en fn_catalogo_para_usuario().
CREATE VIEW v_productos_precio_vigente AS
SELECT
    p.id AS producto_id,
    p.referencia,
    p.nombre,
    p.slug,
    p.descripcion,
    p.tipo_producto_id,
    p.marca_id,
    p.etiqueta_energetica,
    p.imagen_principal_id,
    p.imagen_plano_id,
    pp.precio,
    pp.moneda,
    pp.fecha_inicio AS precio_fecha_inicio
FROM productos p
LEFT JOIN producto_precios pp
    ON pp.producto_id = p.id
   AND pp.borrado = FALSE
   AND pp.fecha_inicio <= fn_hoy()
   AND (pp.fecha_fin IS NULL OR pp.fecha_fin > fn_hoy())
WHERE p.borrado = FALSE
  AND p.activo = TRUE;

-- Vista de descuentos por cliente/producto efectivos hoy.
CREATE VIEW v_descuentos_cliente_producto_vigentes AS
SELECT cliente_id, producto_id, descuento_porcentaje
FROM descuentos_cliente_producto
WHERE borrado = FALSE
  AND fecha_inicio <= fn_hoy()
  AND (fecha_fin IS NULL OR fecha_fin > fn_hoy());

-- Vista de promociones generales vigentes hoy.
CREATE VIEW v_promociones_tienda_vigentes AS
SELECT id, nombre, descripcion, descuento_porcentaje, fecha_inicio, fecha_fin
FROM promociones_tienda
WHERE borrado = FALSE
  AND activa = TRUE
  AND fecha_inicio <= fn_hoy()
  AND (fecha_fin IS NULL OR fecha_fin > fn_hoy());


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0002_auth_rls.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0002: Integración con Supabase Auth + Row Level Security
--
-- Modelo de autorización (PRD §3 y §10.3: los permisos se comprueban en el
-- backend; RLS es la frontera de seguridad):
--   * anon          → catálogo publicado y precios públicos. Nada más.
--   * cliente       → sus datos, sus pedidos, precios efectivos (vía RPC).
--   * comercial     → clientes asignados, sus pedidos y condiciones; confirma
--                     pedidos y ajusta descuentos (vía RPC).
--   * admin         → todo.
--   * Todas las escrituras comerciales se hacen a través de funciones RPC
--     (0003), nunca con DML directo del cliente.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- Helpers de rol (SECURITY DEFINER: las políticas y RPCs pueden consultarlos
-- sin exponer las tablas).
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION fn_rol_usuario()
RETURNS rol_usuario
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT rol FROM usuarios
    WHERE id = auth.uid() AND borrado = FALSE AND activo = TRUE;
$$;

CREATE OR REPLACE FUNCTION fn_es_admin()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT COALESCE(fn_rol_usuario() = 'admin', FALSE);
$$;

CREATE OR REPLACE FUNCTION fn_es_comercial()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT COALESCE(fn_rol_usuario() = 'comercial', FALSE);
$$;

-- ¿El usuario autenticado es el comercial responsable del cliente indicado?
CREATE OR REPLACE FUNCTION fn_comercial_responsable(p_cliente UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1 FROM usuarios
        WHERE id = p_cliente
          AND id_comercial = auth.uid()
          AND rol = 'cliente'
          AND borrado = FALSE
    );
$$;

-- ---------------------------------------------------------------------------
-- Creación automática del perfil de negocio al registrarse en GoTrue.
-- El rol, el tipo de cliente y los datos fiscales llegan en user_metadata
-- (validados también en la UI de registro; este CHECK es el respaldo).
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION fn_handle_new_user()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_rol  rol_usuario;
    v_tipo tipo_cliente;
BEGIN
    v_rol  := COALESCE(NULLIF(NEW.raw_user_meta_data ->> 'rol', ''), 'cliente');
    IF v_rol NOT IN ('cliente', 'comercial', 'admin') THEN
        v_rol := 'cliente';
    END IF;

    v_tipo := NULLIF(NEW.raw_user_meta_data ->> 'tipo_cliente', '');
    IF v_rol = 'cliente' AND v_tipo IS NULL THEN
        v_tipo := 'particular';
    END IF;

    INSERT INTO usuarios (
        id, nombre, apellidos, email, telefono, rol, tipo_cliente,
        razon_social, nif_cif, pais_facturacion
    ) VALUES (
        NEW.id,
        COALESCE(NULLIF(NEW.raw_user_meta_data ->> 'nombre', ''), split_part(COALESCE(NEW.email, ''), '@', 1)),
        NULLIF(NEW.raw_user_meta_data ->> 'apellidos', ''),
        COALESCE(NEW.email, ''),
        NULLIF(NEW.raw_user_meta_data ->> 'telefono', ''),
        v_rol,
        v_tipo,
        NULLIF(NEW.raw_user_meta_data ->> 'razon_social', ''),
        NULLIF(NEW.raw_user_meta_data ->> 'nif_cif', ''),
        COALESCE(NULLIF(NEW.raw_user_meta_data ->> 'pais_facturacion', ''), 'ES')
    );
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_handle_new_user
AFTER INSERT ON auth.users
FOR EACH ROW EXECUTE FUNCTION fn_handle_new_user();

-- ---------------------------------------------------------------------------
-- Protección de campos sensibles de usuarios.
-- Solo el administrador (o el backend vía RPC, que ejecuta como postgres tras
-- validar) puede cambiar rol, asignación comercial, descuentos o estado.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION fn_usuarios_proteger_campos()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF current_user IN ('postgres', 'service_role') OR fn_es_admin() THEN
        RETURN NEW;
    END IF;

    IF NEW.rol IS DISTINCT FROM OLD.rol
    OR NEW.id_comercial IS DISTINCT FROM OLD.id_comercial
    OR NEW.descuento_porcentaje IS DISTINCT FROM OLD.descuento_porcentaje
    OR NEW.activo IS DISTINCT FROM OLD.activo
    OR NEW.borrado IS DISTINCT FROM OLD.borrado
    OR NEW.deleted_at IS DISTINCT FROM OLD.deleted_at
    OR NEW.deleted_by IS DISTINCT FROM OLD.deleted_by THEN
        RAISE EXCEPTION 'Solo un administrador puede modificar rol, asignación comercial, descuentos o estado del usuario';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_usuarios_proteger_campos
BEFORE UPDATE ON usuarios
FOR EACH ROW EXECUTE FUNCTION fn_usuarios_proteger_campos();

-- ---------------------------------------------------------------------------
-- RLS en todas las tablas.
-- ---------------------------------------------------------------------------

ALTER TABLE usuarios ENABLE ROW LEVEL SECURITY;
ALTER TABLE marcas ENABLE ROW LEVEL SECURITY;
ALTER TABLE tipos_producto ENABLE ROW LEVEL SECURITY;
ALTER TABLE recursos ENABLE ROW LEVEL SECURITY;
ALTER TABLE productos ENABLE ROW LEVEL SECURITY;
ALTER TABLE categorias ENABLE ROW LEVEL SECURITY;
ALTER TABLE producto_categoria ENABLE ROW LEVEL SECURITY;
ALTER TABLE caracteristicas ENABLE ROW LEVEL SECURITY;
ALTER TABLE producto_caracteristica ENABLE ROW LEVEL SECURITY;
ALTER TABLE caracteristica_tipo_producto ENABLE ROW LEVEL SECURITY;
ALTER TABLE producto_recurso ENABLE ROW LEVEL SECURITY;
ALTER TABLE producto_precios ENABLE ROW LEVEL SECURITY;
ALTER TABLE descuentos_cliente_producto ENABLE ROW LEVEL SECURITY;
ALTER TABLE promociones_tienda ENABLE ROW LEVEL SECURITY;
ALTER TABLE pedidos ENABLE ROW LEVEL SECURITY;
ALTER TABLE pedido_lineas ENABLE ROW LEVEL SECURITY;
ALTER TABLE pedido_historial_estados ENABLE ROW LEVEL SECURITY;
ALTER TABLE auditoria ENABLE ROW LEVEL SECURITY;

-- ---------------------------------------------------------------------------
-- Usuarios: cada uno ve su fila; el comercial ve sus clientes asignados;
-- el admin ve todo. El perfil se crea solo con el trigger (sin INSERT directo).
-- ---------------------------------------------------------------------------

CREATE POLICY pol_usuarios_select ON usuarios
    FOR SELECT
    USING (
        fn_es_admin()
        OR id = auth.uid()
        OR (fn_es_comercial() AND id_comercial = auth.uid())
    );

CREATE POLICY pol_usuarios_update ON usuarios
    FOR UPDATE
    USING (fn_es_admin() OR id = auth.uid())
    WITH CHECK (fn_es_admin() OR id = auth.uid());

REVOKE INSERT ON usuarios FROM anon, authenticated;

-- ---------------------------------------------------------------------------
-- Catálogo: lectura pública solo de lo publicado; escritura solo admin.
-- Nota: las tablas de relación "cuelgan" del estado de publicación del
-- producto para no filtrar información de productos no publicados.
-- ---------------------------------------------------------------------------

CREATE POLICY pol_productos_select ON productos
    FOR SELECT
    USING (borrado = FALSE AND (activo = TRUE OR fn_es_admin()));

CREATE POLICY pol_productos_insert ON productos
    FOR INSERT WITH CHECK (fn_es_admin());

CREATE POLICY pol_productos_update ON productos
    FOR UPDATE
    USING (fn_es_admin())
    WITH CHECK (fn_es_admin());

CREATE POLICY pol_marcas_select ON marcas
    FOR SELECT
    USING (borrado = FALSE AND (activo = TRUE OR fn_es_admin()));

CREATE POLICY pol_marcas_insert ON marcas
    FOR INSERT WITH CHECK (fn_es_admin());

CREATE POLICY pol_marcas_update ON marcas
    FOR UPDATE
    USING (fn_es_admin())
    WITH CHECK (fn_es_admin());

CREATE POLICY pol_tipos_select ON tipos_producto
    FOR SELECT
    USING (borrado = FALSE AND (activo = TRUE OR fn_es_admin()));

CREATE POLICY pol_tipos_insert ON tipos_producto
    FOR INSERT WITH CHECK (fn_es_admin());

CREATE POLICY pol_tipos_update ON tipos_producto
    FOR UPDATE
    USING (fn_es_admin())
    WITH CHECK (fn_es_admin());

CREATE POLICY pol_categorias_select ON categorias
    FOR SELECT
    USING (borrado = FALSE AND (activo = TRUE OR fn_es_admin()));

CREATE POLICY pol_categorias_insert ON categorias
    FOR INSERT WITH CHECK (fn_es_admin());

CREATE POLICY pol_categorias_update ON categorias
    FOR UPDATE
    USING (fn_es_admin())
    WITH CHECK (fn_es_admin());

CREATE POLICY pol_caracteristicas_select ON caracteristicas
    FOR SELECT
    USING (borrado = FALSE AND (activo = TRUE OR fn_es_admin()));

CREATE POLICY pol_caracteristicas_insert ON caracteristicas
    FOR INSERT WITH CHECK (fn_es_admin());

CREATE POLICY pol_caracteristicas_update ON caracteristicas
    FOR UPDATE
    USING (fn_es_admin())
    WITH CHECK (fn_es_admin());

CREATE POLICY pol_caracteristica_tipo_select ON caracteristica_tipo_producto
    FOR SELECT
    USING (borrado = FALSE);

CREATE POLICY pol_caracteristica_tipo_insert ON caracteristica_tipo_producto
    FOR INSERT WITH CHECK (fn_es_admin());

CREATE POLICY pol_caracteristica_tipo_update ON caracteristica_tipo_producto
    FOR UPDATE
    USING (fn_es_admin())
    WITH CHECK (fn_es_admin());

CREATE POLICY pol_producto_categoria_select ON producto_categoria
    FOR SELECT
    USING (
        borrado = FALSE
        AND (fn_es_admin() OR EXISTS (
            SELECT 1 FROM productos p
            WHERE p.id = producto_id AND p.borrado = FALSE AND p.activo = TRUE
        ))
    );

CREATE POLICY pol_producto_categoria_insert ON producto_categoria
    FOR INSERT WITH CHECK (fn_es_admin());

CREATE POLICY pol_producto_categoria_update ON producto_categoria
    FOR UPDATE
    USING (fn_es_admin())
    WITH CHECK (fn_es_admin());

CREATE POLICY pol_producto_caracteristica_select ON producto_caracteristica
    FOR SELECT
    USING (
        borrado = FALSE
        AND (fn_es_admin() OR EXISTS (
            SELECT 1 FROM productos p
            WHERE p.id = producto_id AND p.borrado = FALSE AND p.activo = TRUE
        ))
    );

CREATE POLICY pol_producto_caracteristica_insert ON producto_caracteristica
    FOR INSERT WITH CHECK (fn_es_admin());

CREATE POLICY pol_producto_caracteristica_update ON producto_caracteristica
    FOR UPDATE
    USING (fn_es_admin())
    WITH CHECK (fn_es_admin());

CREATE POLICY pol_producto_recurso_select ON producto_recurso
    FOR SELECT
    USING (
        borrado = FALSE
        AND (fn_es_admin() OR EXISTS (
            SELECT 1 FROM productos p
            WHERE p.id = producto_id AND p.borrado = FALSE AND p.activo = TRUE
        ))
    );

CREATE POLICY pol_producto_recurso_insert ON producto_recurso
    FOR INSERT WITH CHECK (fn_es_admin());

CREATE POLICY pol_producto_recurso_update ON producto_recurso
    FOR UPDATE
    USING (fn_es_admin())
    WITH CHECK (fn_es_admin());

-- Recursos: públicos si están activos y (son iconos o pertenecen a un producto
-- publicado). Los recursos privados/inactivos solo los ve el admin.
CREATE POLICY pol_recursos_select ON recursos
    FOR SELECT
    USING (
        borrado = FALSE
        AND (fn_es_admin()
            OR (activo = TRUE AND (
                tipo = 'icono_svg'
                OR EXISTS (
                    SELECT 1 FROM productos p
                    WHERE p.borrado = FALSE AND p.activo = TRUE
                      AND (p.imagen_principal_id = recursos.id OR p.imagen_plano_id = recursos.id)
                )
                OR EXISTS (
                    SELECT 1 FROM producto_recurso pr
                    JOIN productos p ON p.id = pr.producto_id
                    WHERE pr.recurso_id = recursos.id AND pr.borrado = FALSE
                      AND p.borrado = FALSE AND p.activo = TRUE
                )
                OR EXISTS (
                    SELECT 1 FROM caracteristicas c
                    WHERE c.icono_recurso_id = recursos.id
                      AND c.borrado = FALSE AND c.activo = TRUE
                )
            ))
        )
    );

CREATE POLICY pol_recursos_insert ON recursos
    FOR INSERT WITH CHECK (fn_es_admin());

CREATE POLICY pol_recursos_update ON recursos
    FOR UPDATE
    USING (fn_es_admin())
    WITH CHECK (fn_es_admin());

-- ---------------------------------------------------------------------------
-- Precios: el público ve el periodo vigente; el admin ve el histórico.
-- Solo el admin escribe (el RPC de pedidos calcula, no escribe precios).
-- ---------------------------------------------------------------------------

CREATE POLICY pol_precios_select ON producto_precios
    FOR SELECT
    USING (
        borrado = FALSE
        AND (
            fn_es_admin()
            OR (fecha_inicio <= fn_hoy() AND (fecha_fin IS NULL OR fecha_fin > fn_hoy()))
        )
    );

CREATE POLICY pol_precios_insert ON producto_precios
    FOR INSERT WITH CHECK (fn_es_admin());

CREATE POLICY pol_precios_update ON producto_precios
    FOR UPDATE
    USING (fn_es_admin())
    WITH CHECK (fn_es_admin());

-- ---------------------------------------------------------------------------
-- Descuentos por cliente/producto: cliente ve los suyos; comercial los de sus
-- clientes; admin todos. Escribe el admin o el comercial responsable.
-- ---------------------------------------------------------------------------

CREATE POLICY pol_descuentos_select ON descuentos_cliente_producto
    FOR SELECT
    USING (
        borrado = FALSE
        AND (
            fn_es_admin()
            OR cliente_id = auth.uid()
            OR (fn_es_comercial() AND fn_comercial_responsable(cliente_id))
        )
    );

CREATE POLICY pol_descuentos_insert ON descuentos_cliente_producto
    FOR INSERT
    WITH CHECK (fn_es_admin() OR (fn_es_comercial() AND fn_comercial_responsable(cliente_id)));

CREATE POLICY pol_descuentos_update ON descuentos_cliente_producto
    FOR UPDATE
    USING (fn_es_admin() OR (fn_es_comercial() AND fn_comercial_responsable(cliente_id)))
    WITH CHECK (fn_es_admin() OR (fn_es_comercial() AND fn_comercial_responsable(cliente_id)));

-- ---------------------------------------------------------------------------
-- Promociones de tienda: visibles para usuarios autenticados; escribe el admin.
-- ---------------------------------------------------------------------------

CREATE POLICY pol_promociones_select ON promociones_tienda
    FOR SELECT
    USING (borrado = FALSE AND (fn_es_admin() OR auth.uid() IS NOT NULL));

CREATE POLICY pol_promociones_insert ON promociones_tienda
    FOR INSERT WITH CHECK (fn_es_admin());

CREATE POLICY pol_promociones_update ON promociones_tienda
    FOR UPDATE
    USING (fn_es_admin())
    WITH CHECK (fn_es_admin());

-- ---------------------------------------------------------------------------
-- Pedidos y líneas: el cliente ve los suyos, el comercial los de su cartera,
-- el admin todos. NO hay DML directo para la aplicación: crear/editar/
-- cancelar/confirmar se hace con los RPC de 0003 (transaccionales y auditados).
-- ---------------------------------------------------------------------------

CREATE POLICY pol_pedidos_select ON pedidos
    FOR SELECT
    USING (
        borrado = FALSE
        AND (
            fn_es_admin()
            OR cliente_id = auth.uid()
            OR (fn_es_comercial() AND comercial_id = auth.uid())
        )
    );

CREATE POLICY pol_pedido_lineas_select ON pedido_lineas
    FOR SELECT
    USING (
        borrado = FALSE
        AND (
            fn_es_admin()
            OR pedido_id IN (SELECT id FROM pedidos WHERE cliente_id = auth.uid())
            OR (fn_es_comercial() AND pedido_id IN (SELECT id FROM pedidos WHERE comercial_id = auth.uid()))
        )
    );

-- Historial de estados: misma visibilidad que el pedido.
CREATE POLICY pol_pedido_historial_select ON pedido_historial_estados
    FOR SELECT
    USING (
        fn_es_admin()
        OR pedido_id IN (SELECT id FROM pedidos WHERE cliente_id = auth.uid())
        OR (fn_es_comercial() AND pedido_id IN (SELECT id FROM pedidos WHERE comercial_id = auth.uid()))
    );

-- ---------------------------------------------------------------------------
-- Auditoría: solo lectura para admin. Solo inserción (triggers/RPC).
-- ---------------------------------------------------------------------------

CREATE POLICY pol_auditoria_select ON auditoria
    FOR SELECT
    USING (fn_es_admin());

REVOKE INSERT, UPDATE, DELETE ON auditoria FROM anon, authenticated;
REVOKE INSERT, UPDATE, DELETE ON pedido_historial_estados FROM anon, authenticated;

-- ---------------------------------------------------------------------------
-- Vistas: v_productos_precio_vigente es pública (solo precios públicos).
-- Las vistas de descuentos y promociones NO se exponen al cliente: las usan
-- los RPC con SECURITY DEFINER.
-- ---------------------------------------------------------------------------

GRANT SELECT ON v_productos_precio_vigente TO anon, authenticated;
REVOKE ALL ON v_descuentos_cliente_producto_vigentes FROM anon, authenticated;
REVOKE ALL ON v_promociones_tienda_vigentes FROM anon, authenticated;


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0003_rpc_funciones.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0003: Funciones RPC de negocio
--
-- Todas son SECURITY DEFINER y validan permisos internamente (PRD §10.3:
-- no se confía en datos enviados por el cliente). La aplicación (web y móvil)
-- llama a estas funciones con supabase-js (.rpc); NO hay DML directo sobre
-- pedidos, líneas, descuentos ni usuarios.
--
-- Regla de descuentos implementada (PRD §6.3 + nota 4 del esquema v0.5):
--   1. Precio base vigente (sin IVA).
--   2. El descuento específico cliente/producto SUSTITUYE al general del cliente
--      (una fila con 0% es una excepción válida).
--   3. Después se compara con la mejor promoción de tienda vigente y gana el
--      porcentaje MAYOR. Nunca se acumulan. (Supuesto documentado: resuelve
--      provisionalmente la decisión pendiente nº 1 del PRD.)
--
-- SUPUESTO MVP (PRD §14-4 pendiente): IVA = 0% en las líneas; los precios de
-- catálogo son SIN IVA y los impuestos no se muestran en las fichas.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- Núcleo de tarifas: precio efectivo de un producto para un cliente.
-- El llamante solo puede consultar sus propias condiciones o las de un
-- cliente asignado (comercial) — nada de sondear descuentos ajenos.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_calcular_precio(p_producto UUID, p_cliente UUID DEFAULT NULL)
RETURNS TABLE (
    precio_base NUMERIC,
    descuento_pct NUMERIC,
    descuento_origen VARCHAR,
    precio_final NUMERIC
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_base   NUMERIC(12,2);
    v_gen    NUMERIC(5,2) := 0;
    v_esp    NUMERIC(5,2);
    v_promo  NUMERIC(5,2) := 0;
    v_disc   NUMERIC(5,2) := 0;
    v_origen VARCHAR(30) := 'ninguno';
    v_uid    UUID := auth.uid();
BEGIN
    IF p_cliente IS NOT NULL THEN
        IF NOT (fn_es_admin() OR p_cliente = v_uid OR fn_comercial_responsable(p_cliente)) THEN
            RAISE EXCEPTION 'Sin permiso para consultar las condiciones de ese cliente';
        END IF;
        IF NOT EXISTS (
            SELECT 1 FROM usuarios WHERE id = p_cliente AND rol = 'cliente' AND borrado = FALSE
        ) THEN
            RAISE EXCEPTION 'El cliente % no existe o no está activo', p_cliente;
        END IF;
    END IF;

    SELECT precio INTO v_base
    FROM v_productos_precio_vigente
    WHERE producto_id = p_producto;

    IF v_base IS NULL THEN
        RAISE EXCEPTION 'El producto % no está publicado o no tiene precio vigente', p_producto;
    END IF;

    IF p_cliente IS NOT NULL THEN
        SELECT descuento_porcentaje INTO v_gen
        FROM usuarios WHERE id = p_cliente;

        SELECT descuento_porcentaje INTO v_esp
        FROM v_descuentos_cliente_producto_vigentes
        WHERE cliente_id = p_cliente AND producto_id = p_producto;

        SELECT COALESCE(MAX(descuento_porcentaje), 0) INTO v_promo
        FROM v_promociones_tienda_vigentes;

        IF v_esp IS NOT NULL THEN
            v_disc := v_esp;
            v_origen := 'cliente_producto';
        ELSIF v_gen > 0 THEN
            v_disc := v_gen;
            v_origen := 'cliente_general';
        END IF;

        IF v_promo > v_disc THEN
            v_disc := v_promo;
            v_origen := 'promocion_tienda';
        END IF;
    END IF;

    precio_base := v_base;
    descuento_pct := v_disc;
    descuento_origen := v_origen;
    precio_final := round(v_base * (1 - v_disc / 100.0), 2);
    RETURN NEXT;
END;
$$;

-- ---------------------------------------------------------------------------
-- Catálogo para el usuario actual: precios públicos (anónimo) o condiciones
-- efectivas (cliente autenticado). El comercial/admin navega a precio base.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_catalogo_usuario(
    p_busqueda  TEXT DEFAULT NULL,
    p_categoria UUID DEFAULT NULL,
    p_marca     UUID DEFAULT NULL,
    p_limite    INT DEFAULT 100,
    p_offset    INT DEFAULT 0,
    p_cliente   UUID DEFAULT NULL
)
RETURNS TABLE (
    producto_id        UUID,
    referencia         VARCHAR,
    nombre             VARCHAR,
    slug               VARCHAR,
    descripcion        TEXT,
    marca              VARCHAR,
    tipo               VARCHAR,
    categorias         TEXT[],
    etiqueta_energetica VARCHAR,
    destacado          BOOLEAN,
    precio_base        NUMERIC,
    precio_final       NUMERIC,
    descuento_pct      NUMERIC,
    descuento_origen   VARCHAR,
    moneda             CHAR,
    imagen_url         TEXT
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_cliente UUID;
BEGIN
    -- Un comercial puede consultar el catálogo con las condiciones de un
    -- cliente asignado (para crear pedidos en su nombre).
    IF p_cliente IS NOT NULL
       AND NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente)) THEN
        RAISE EXCEPTION 'Sin permiso para consultar las condiciones de ese cliente';
    END IF;

    IF fn_es_comercial() OR fn_es_admin() THEN
        v_cliente := p_cliente; -- NULL => precios base
    ELSE
        v_cliente := auth.uid();
        IF v_cliente IS NOT NULL
           AND NOT EXISTS (SELECT 1 FROM usuarios WHERE id = v_cliente AND rol = 'cliente' AND borrado = FALSE) THEN
            v_cliente := NULL;
        END IF;
    END IF;

    IF p_limite IS NULL OR p_limite <= 0 OR p_limite > 200 THEN p_limite := 200; END IF;
    IF p_offset IS NULL OR p_offset < 0 THEN p_offset := 0; END IF;

    RETURN QUERY
    SELECT
        v.producto_id,
        v.referencia,
        v.nombre,
        v.slug,
        v.descripcion,
        m.nombre,
        t.nombre,
        ARRAY(
            SELECT c2.nombre
            FROM producto_categoria pc2
            JOIN categorias c2 ON c2.id = pc2.categoria_id AND c2.borrado = FALSE
            WHERE pc2.producto_id = v.producto_id AND pc2.borrado = FALSE
            ORDER BY c2.orden, c2.nombre
        )::text[],
        v.etiqueta_energetica,
        p.destacado,
        v.precio,
        COALESCE(d.precio_final, v.precio),
        COALESCE(d.descuento_pct, 0),
        COALESCE(d.descuento_origen, 'ninguno'),
        v.moneda,
        (SELECT r.url FROM recursos r WHERE r.id = v.imagen_principal_id)
    FROM v_productos_precio_vigente v
    JOIN productos p ON p.id = v.producto_id
    LEFT JOIN marcas m ON m.id = p.marca_id
    LEFT JOIN tipos_producto t ON t.id = v.tipo_producto_id
    LEFT JOIN LATERAL fn_calcular_precio(v.producto_id, v_cliente) d ON TRUE
    WHERE v.precio IS NOT NULL
      AND (p_busqueda IS NULL
           OR v.nombre ILIKE '%' || p_busqueda || '%'
           OR v.referencia ILIKE '%' || p_busqueda || '%')
      AND (p_categoria IS NULL OR EXISTS (
            SELECT 1 FROM producto_categoria pc
            WHERE pc.producto_id = v.producto_id
              AND pc.categoria_id = p_categoria
              AND pc.borrado = FALSE
          ))
      AND (p_marca IS NULL OR p.marca_id = p_marca)
    ORDER BY p.destacado DESC, v.nombre ASC
    LIMIT p_limite OFFSET p_offset;
END;
$$;

-- ---------------------------------------------------------------------------
-- Ficha de producto: datos + precio efectivo + características + galería.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_producto_detalle(p_producto UUID, p_cliente UUID DEFAULT NULL)
RETURNS TABLE (
    producto_id         UUID,
    referencia          VARCHAR,
    nombre              VARCHAR,
    slug                VARCHAR,
    descripcion         TEXT,
    marca               VARCHAR,
    tipo                VARCHAR,
    categorias          TEXT[],
    etiqueta_energetica VARCHAR,
    destacado           BOOLEAN,
    precio_base         NUMERIC,
    precio_final        NUMERIC,
    descuento_pct       NUMERIC,
    descuento_origen    VARCHAR,
    moneda              CHAR,
    imagen_url          TEXT,
    plano_url           TEXT,
    caracteristicas     JSONB,
    galeria             JSONB
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_cliente UUID;
BEGIN
    IF NOT (fn_es_admin() OR EXISTS (
        SELECT 1 FROM productos WHERE id = p_producto AND borrado = FALSE AND activo = TRUE
    )) THEN
        RETURN; -- sin filas: producto no publicado
    END IF;

    IF p_cliente IS NOT NULL
       AND NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente)) THEN
        RAISE EXCEPTION 'Sin permiso para consultar las condiciones de ese cliente';
    END IF;

    IF fn_es_comercial() OR fn_es_admin() THEN
        v_cliente := p_cliente;
    ELSE
        v_cliente := auth.uid();
    END IF;

    RETURN QUERY
    SELECT
        v.producto_id,
        v.referencia,
        v.nombre,
        v.slug,
        v.descripcion,
        m.nombre,
        t.nombre,
        ARRAY(
            SELECT c2.nombre
            FROM producto_categoria pc2
            JOIN categorias c2 ON c2.id = pc2.categoria_id AND c2.borrado = FALSE
            WHERE pc2.producto_id = v.producto_id AND pc2.borrado = FALSE
            ORDER BY c2.orden, c2.nombre
        )::text[],
        v.etiqueta_energetica,
        p.destacado,
        v.precio,
        COALESCE(d.precio_final, v.precio),
        COALESCE(d.descuento_pct, 0),
        COALESCE(d.descuento_origen, 'ninguno'),
        v.moneda,
        (SELECT r.url FROM recursos r WHERE r.id = v.imagen_principal_id),
        (SELECT r.url FROM recursos r WHERE r.id = v.imagen_plano_id),
        (
            SELECT COALESCE(jsonb_agg(j), '[]'::jsonb)
            FROM (
                SELECT jsonb_build_object(
                    'clave',  c.clave,
                    'nombre', c.nombre,
                    'unidad', c.unidad,
                    'grupo',  c.grupo,
                    'orden',  c.orden,
                    'valor',  CASE c.tipo_dato
                        WHEN 'texto'    THEN to_jsonb(pcv.valor_texto)
                        WHEN 'numero'   THEN to_jsonb(pcv.valor_numero)
                        WHEN 'booleano' THEN to_jsonb(pcv.valor_booleano)
                    END
                ) AS j
                FROM producto_caracteristica pcv
                JOIN caracteristicas c ON c.id = pcv.caracteristica_id
                WHERE pcv.producto_id = v.producto_id
                  AND pcv.borrado = FALSE AND c.borrado = FALSE
                ORDER BY c.grupo, c.orden, c.nombre
            ) x
        ),
        (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'url', r.url, 'alt', r.texto_alternativo,
                    'tipo', pr.tipo_en_producto, 'orden', pr.orden
                ) ORDER BY pr.orden
            ), '[]'::jsonb)
            FROM producto_recurso pr
            JOIN recursos r ON r.id = pr.recurso_id
            WHERE pr.producto_id = v.producto_id
              AND pr.borrado = FALSE AND r.borrado = FALSE
        )
    FROM v_productos_precio_vigente v
    JOIN productos p ON p.id = v.producto_id
    LEFT JOIN marcas m ON m.id = p.marca_id
    LEFT JOIN tipos_producto t ON t.id = v.tipo_producto_id
    LEFT JOIN LATERAL fn_calcular_precio(v.producto_id, v_cliente) d ON TRUE
    WHERE v.producto_id = p_producto;
END;
$$;

-- ---------------------------------------------------------------------------
-- Cálculo de líneas (interno de crear/editar pedido): congela precio,
-- descuento e importes. Los importes del cliente nunca se toman como válidos.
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
    v_item RECORD;
    v_pre  RECORD;
    v_iva  NUMERIC(5,2) := 0.00; -- SUPUESTO MVP: fiscal pendiente (PRD §14-4)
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
-- Crear pedido (estado inicial: solicitado). Cliente: para sí mismo.
-- Comercial: para un cliente asignado. Admin: para cualquier cliente.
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
    v_uid     UUID := auth.uid();
    v_rol     rol_usuario;
    v_cliente UUID;
    v_pedido  UUID;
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

    PERFORM set_config('app.nota_estado', 'Pedido creado', true);

    INSERT INTO pedidos (cliente_id, creado_por, comercial_id, observaciones)
    VALUES (
        v_cliente,
        v_uid,
        (SELECT id_comercial FROM usuarios WHERE id = v_cliente),
        p_observaciones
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
-- Editar pedido: sustituye las líneas recalculándolas en el servidor.
-- Solo mientras el pedido está "solicitado".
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
    v_pedido RECORD;
    v_uid    UUID := auth.uid();
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Se requiere autenticación';
    END IF;

    SELECT cliente_id, estado, creado_por, comercial_id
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

    PERFORM set_config('app.nota_estado', 'Pedido editado', true);

    UPDATE pedidos
    SET observaciones = COALESCE(p_observaciones, observaciones)
    WHERE id = p_pedido;

    DELETE FROM pedido_lineas WHERE pedido_id = p_pedido; -- auditado por trigger

    INSERT INTO pedido_lineas (
        pedido_id, producto_id, referencia_producto, nombre_producto, cantidad,
        precio_unitario, descuento_porcentaje, descuento_origen, descuento_importe,
        iva_porcentaje, base_imponible, cuota_iva, total_linea
    )
    SELECT p_pedido, l.* FROM fn_calcular_lineas(v_pedido.cliente_id, p_lineas) l;
END;
$$;

-- ---------------------------------------------------------------------------
-- Cancelar pedido (solicitado o confirmado; el trigger valida la transición).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION cancelar_pedido(p_pedido UUID, p_nota TEXT DEFAULT NULL)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_pedido RECORD;
    v_uid    UUID := auth.uid();
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Se requiere autenticación';
    END IF;

    SELECT cliente_id, estado, creado_por
    INTO v_pedido
    FROM pedidos WHERE id = p_pedido AND borrado = FALSE
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Pedido no encontrado';
    END IF;
    IF v_pedido.estado NOT IN ('solicitado', 'confirmado') THEN
        RAISE EXCEPTION 'El pedido en estado % no se puede cancelar', v_pedido.estado;
    END IF;

    IF NOT (fn_es_admin()
            OR v_pedido.cliente_id = v_uid
            OR fn_comercial_responsable(v_pedido.cliente_id)) THEN
        RAISE EXCEPTION 'Sin permiso para cancelar este pedido';
    END IF;

    -- PRD §8.5: el cliente solo cancela solicitudes PENDIENTES; la cancelación
    -- de pedidos confirmados queda para el comercial o el administrador.
    IF COALESCE(fn_rol_usuario(), 'cliente') = 'cliente' AND v_pedido.estado <> 'solicitado' THEN
        RAISE EXCEPTION 'El cliente solo puede cancelar solicitudes pendientes';
    END IF;

    PERFORM set_config('app.nota_estado', COALESCE(p_nota, 'Pedido cancelado'), true);
    UPDATE pedidos SET estado = 'cancelado' WHERE id = p_pedido;
END;
$$;

-- ---------------------------------------------------------------------------
-- Confirmar pedido: SOLO el comercial responsable o un admin (PRD §8.4).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION confirmar_pedido(p_pedido UUID, p_nota TEXT DEFAULT NULL)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_pedido RECORD;
    v_uid    UUID := auth.uid();
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Se requiere autenticación';
    END IF;

    SELECT cliente_id, estado, comercial_id
    INTO v_pedido
    FROM pedidos WHERE id = p_pedido AND borrado = FALSE
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Pedido no encontrado';
    END IF;
    IF v_pedido.estado <> 'solicitado' THEN
        RAISE EXCEPTION 'Solo se pueden confirmar pedidos solicitados';
    END IF;

    IF NOT (fn_es_admin() OR v_pedido.comercial_id = v_uid) THEN
        RAISE EXCEPTION 'Solo el comercial responsable o un administrador pueden confirmar';
    END IF;

    PERFORM set_config('app.nota_estado', COALESCE(p_nota, 'Pedido confirmado'), true);
    UPDATE pedidos SET estado = 'confirmado' WHERE id = p_pedido;
END;
$$;

-- ---------------------------------------------------------------------------
-- Avanzar estado: confirmado -> en_preparacion -> completado.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION avanzar_pedido(
    p_pedido UUID,
    p_estado estado_pedido,
    p_nota TEXT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_pedido RECORD;
    v_uid    UUID := auth.uid();
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Se requiere autenticación';
    END IF;
    IF p_estado NOT IN ('en_preparacion', 'completado') THEN
        RAISE EXCEPTION 'Estado destino no permitido';
    END IF;

    SELECT estado, comercial_id
    INTO v_pedido
    FROM pedidos WHERE id = p_pedido AND borrado = FALSE
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Pedido no encontrado';
    END IF;

    IF NOT (fn_es_admin() OR v_pedido.comercial_id = v_uid) THEN
        RAISE EXCEPTION 'Sin permiso para cambiar el estado de este pedido';
    END IF;

    PERFORM set_config('app.nota_estado', COALESCE(p_nota, 'Cambio de estado'), true);
    UPDATE pedidos SET estado = p_estado WHERE id = p_pedido; -- el trigger valida la transición
END;
$$;

-- ---------------------------------------------------------------------------
-- Ajuste de descuento en una línea (PRD §6.5): solo comercial responsable o
-- admin, solo mientras el pedido está solicitado, con trazabilidad (el trigger
-- de auditoría guarda la fila anterior; aquí se anota el historial del pedido).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION ajustar_descuento_linea(
    p_linea_id UUID,
    p_descuento_pct NUMERIC,
    p_nota TEXT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_linea  RECORD;
    v_uid    UUID := auth.uid();
    v_nuevo_pct  NUMERIC(5,2);
    v_nuevo_base NUMERIC(14,2);
    v_nuevo_importe NUMERIC(14,2);
    v_nueva_cuota  NUMERIC(14,2);
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Se requiere autenticación';
    END IF;
    IF p_descuento_pct IS NULL OR p_descuento_pct < 0 OR p_descuento_pct > 100 THEN
        RAISE EXCEPTION 'Descuento fuera de rango';
    END IF;

    SELECT l.*, pe.estado AS pedido_estado, pe.comercial_id, pe.cliente_id
    INTO v_linea
    FROM pedido_lineas l
    JOIN pedidos pe ON pe.id = l.pedido_id
    WHERE l.id = p_linea_id AND l.borrado = FALSE AND pe.borrado = FALSE
    FOR UPDATE OF l;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Línea no encontrada';
    END IF;
    IF v_linea.pedido_estado <> 'solicitado' THEN
        RAISE EXCEPTION 'Solo se pueden ajustar descuentos mientras el pedido está solicitado';
    END IF;
    IF NOT (fn_es_admin() OR v_linea.comercial_id = v_uid) THEN
        RAISE EXCEPTION 'Solo el comercial responsable o un administrador pueden ajustar descuentos';
    END IF;

    v_nuevo_pct := round(p_descuento_pct, 2);
    v_nuevo_base := round(v_linea.precio_unitario * (1 - v_nuevo_pct / 100.0) * v_linea.cantidad, 2);
    -- Importe DEL descuento (no el importe descontado).
    v_nuevo_importe := round((v_linea.precio_unitario - v_linea.precio_unitario * (1 - v_nuevo_pct / 100.0)) * v_linea.cantidad, 2);
    v_nueva_cuota := round(v_nuevo_base * v_linea.iva_porcentaje / 100.0, 2);

    -- Anotación en el historial del pedido (el estado no cambia, por eso no
    -- salta el trigger de historial; se registra manualmente).
    INSERT INTO pedido_historial_estados (pedido_id, estado_anterior, estado_nuevo, cambiado_por, nota)
    VALUES (v_linea.pedido_id, v_linea.pedido_estado, v_linea.pedido_estado, v_uid,
            COALESCE(p_nota, 'Ajuste comercial de descuento en línea'));

    UPDATE pedido_lineas
    SET descuento_porcentaje = v_nuevo_pct,
        descuento_origen = 'ajuste_comercial',
        descuento_importe = v_nuevo_importe,
        base_imponible = v_nuevo_base,
        cuota_iva = v_nueva_cuota,
        total_linea = v_nuevo_base + v_nueva_cuota
    WHERE id = p_linea_id;
END;
$$;

-- ---------------------------------------------------------------------------
-- Gestión comercial (admin / comercial de la cartera).
-- ---------------------------------------------------------------------------

-- Asignar comercial a un cliente. Solo admin. Con trazabilidad.
CREATE OR REPLACE FUNCTION asignar_comercial(p_cliente_id UUID, p_comercial_id UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_antes JSONB;
BEGIN
    IF NOT fn_es_admin() THEN
        RAISE EXCEPTION 'Solo un administrador puede asignar comerciales';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM usuarios WHERE id = p_cliente_id AND rol = 'cliente' AND borrado = FALSE) THEN
        RAISE EXCEPTION 'Cliente inválido';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM usuarios WHERE id = p_comercial_id AND rol = 'comercial' AND activo = TRUE AND borrado = FALSE) THEN
        RAISE EXCEPTION 'Comercial inválido o inactivo';
    END IF;

    SELECT to_jsonb(u) INTO v_antes FROM usuarios u WHERE id = p_cliente_id;

    UPDATE usuarios SET id_comercial = p_comercial_id WHERE id = p_cliente_id;

    INSERT INTO auditoria (tabla, registro_id, accion, realizado_por, datos_anteriores, datos_nuevos)
    VALUES ('usuarios', p_cliente_id, 'asignar_comercial', auth.uid(), v_antes,
            (SELECT to_jsonb(u) FROM usuarios u WHERE id = p_cliente_id));
END;
$$;

-- Descuento general del cliente. Admin o comercial responsable. Con trazabilidad.
CREATE OR REPLACE FUNCTION asignar_descuento_cliente(p_cliente_id UUID, p_descuento_pct NUMERIC)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_antes JSONB;
BEGIN
    IF p_descuento_pct IS NULL OR p_descuento_pct < 0 OR p_descuento_pct > 100 THEN
        RAISE EXCEPTION 'Descuento fuera de rango';
    END IF;
    IF NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente_id)) THEN
        RAISE EXCEPTION 'Sin permiso para modificar el descuento de este cliente';
    END IF;

    SELECT to_jsonb(u) INTO v_antes FROM usuarios u WHERE id = p_cliente_id;

    UPDATE usuarios SET descuento_porcentaje = round(p_descuento_pct, 2) WHERE id = p_cliente_id;

    INSERT INTO auditoria (tabla, registro_id, accion, realizado_por, datos_anteriores, datos_nuevos)
    VALUES ('usuarios', p_cliente_id, 'asignar_descuento_cliente', auth.uid(), v_antes,
            (SELECT to_jsonb(u) FROM usuarios u WHERE id = p_cliente_id));
END;
$$;

-- Descuento específico cliente/producto (sustituye al general para ese producto).
CREATE OR REPLACE FUNCTION asignar_descuento_cliente_producto(
    p_cliente_id UUID,
    p_producto_id UUID,
    p_descuento_pct NUMERIC,
    p_fecha_fin DATE DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_row UUID;
BEGIN
    IF p_descuento_pct IS NULL OR p_descuento_pct < 0 OR p_descuento_pct > 100 THEN
        RAISE EXCEPTION 'Descuento fuera de rango';
    END IF;
    IF NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente_id)) THEN
        RAISE EXCEPTION 'Sin permiso para modificar descuentos de este cliente';
    END IF;
    IF p_fecha_fin IS NOT NULL AND p_fecha_fin <= fn_hoy() THEN
        RAISE EXCEPTION 'La fecha de fin debe ser futura';
    END IF;

    INSERT INTO descuentos_cliente_producto (cliente_id, producto_id, descuento_porcentaje, fecha_fin, creado_por)
    VALUES (p_cliente_id, p_producto_id, round(p_descuento_pct, 2), p_fecha_fin, auth.uid())
    RETURNING id INTO v_row;

    INSERT INTO auditoria (tabla, registro_id, accion, realizado_por, datos_anteriores, datos_nuevos)
    VALUES ('descuentos_cliente_producto', v_row, 'INSERT', auth.uid(), NULL,
            (SELECT to_jsonb(d) FROM descuentos_cliente_producto d WHERE id = v_row));
END;
$$;

-- Anular (borrado lógico) un descuento específico vigente.
CREATE OR REPLACE FUNCTION anular_descuento_cliente_producto(
    p_cliente_id UUID,
    p_producto_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente_id)) THEN
        RAISE EXCEPTION 'Sin permiso para modificar descuentos de este cliente';
    END IF;

    UPDATE descuentos_cliente_producto
    SET borrado = TRUE, deleted_at = now(), deleted_by = auth.uid()
    WHERE cliente_id = p_cliente_id
      AND producto_id = p_producto_id
      AND borrado = FALSE;
END;
$$;


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0004_precios.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0004: Precios — actualización transaccional (admin).
--
-- Cierra el periodo vigente y abre uno nuevo en la misma transacción.
-- Si el precio vigente se creó hoy, se actualiza en su lugar (la granularidad
-- del histórico de precios es diaria, coherente con el EXCLUDE del esquema).
-- ============================================================================

CREATE OR REPLACE FUNCTION actualizar_precio(p_producto UUID, p_precio NUMERIC)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT fn_es_admin() THEN
        RAISE EXCEPTION 'Solo un administrador puede actualizar precios';
    END IF;
    IF p_precio IS NULL OR p_precio < 0 THEN
        RAISE EXCEPTION 'Precio inválido';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM productos WHERE id = p_producto AND borrado = FALSE) THEN
        RAISE EXCEPTION 'Producto no encontrado';
    END IF;

    IF EXISTS (
        SELECT 1 FROM producto_precios
        WHERE producto_id = p_producto
          AND borrado = FALSE
          AND fecha_inicio = fn_hoy()
          AND (fecha_fin IS NULL OR fecha_fin > fn_hoy())
    ) THEN
        -- Mismo día: se corrige el precio vigente (sin crear duplicado).
        UPDATE producto_precios
        SET precio = round(p_precio, 2)
        WHERE producto_id = p_producto
          AND borrado = FALSE
          AND fecha_inicio = fn_hoy()
          AND (fecha_fin IS NULL OR fecha_fin > fn_hoy());
    ELSE
        -- Cerrar el periodo vigente (fecha_fin exclusiva) y abrir uno nuevo.
        UPDATE producto_precios
        SET fecha_fin = fn_hoy()
        WHERE producto_id = p_producto
          AND borrado = FALSE
          AND (fecha_fin IS NULL OR fecha_fin > fn_hoy());

        INSERT INTO producto_precios (producto_id, precio, fecha_inicio, creado_por)
        VALUES (p_producto, round(p_precio, 2), fn_hoy(), auth.uid());
    END IF;
END;
$$;


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0005_catalogo_combustible.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0005: Catálogo — combustible de las categorías + filtro por combustible
--
-- Añade la dimensión "combustible" (pellets/lena) a las categorías y publica
-- fn_catalogo_usuario_v2: misma firma y resultado que fn_catalogo_usuario
-- (0003) con un parámetro adicional p_combustible y su filtro correspondiente.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. Columna combustible en categorías. NULL = categoría sin combustible
--    (dimensiones transversales, p. ej. estilo).
-- ---------------------------------------------------------------------------
ALTER TABLE categorias
    ADD COLUMN combustible TEXT,
    ADD CONSTRAINT chk_categorias_combustible
        CHECK (combustible IN ('pellets', 'lena'));

-- ---------------------------------------------------------------------------
-- 2. Asignación de combustible a las categorías existentes.
-- ---------------------------------------------------------------------------
UPDATE categorias SET combustible = 'pellets'
WHERE clave IN ('pellet', 'aire', 'insertable', 'canalizada');

UPDATE categorias SET combustible = 'lena'
WHERE clave IN ('lena', 'fundicion', 'ventilada', 'hogares');

-- ---------------------------------------------------------------------------
-- 3. Nuevas categorías (mismos IDs que en seed.sql). ON CONFLICT sobre la
--    clave (índice único parcial con borrado = FALSE): si un despliegue ya
--    tiene una categoría activa 'hidro'/'estufas' con otro UUID, se omite en
--    lugar de abortar la migración; el seed ya cubre el conflicto por id.
-- ---------------------------------------------------------------------------
INSERT INTO categorias (id, nombre, clave, grupo, orden, combustible) VALUES
('c1000000-0000-4000-8000-000000000009', 'Hidro',   'hidro',   'Instalación', 4, 'pellets'),
('c1000000-0000-4000-8000-000000000010', 'Estufas', 'estufas', 'Estilo',      3, 'lena')
ON CONFLICT (clave) WHERE borrado = FALSE DO NOTHING;

-- ---------------------------------------------------------------------------
-- 4. fn_catalogo_usuario_v2: catálogo con filtro por combustible.
--    Copia exacta de fn_catalogo_usuario (0003) + p_combustible.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_catalogo_usuario_v2(
    p_busqueda     TEXT DEFAULT NULL,
    p_combustible  TEXT DEFAULT NULL,
    p_categoria    UUID DEFAULT NULL,
    p_marca        UUID DEFAULT NULL,
    p_limite       INT DEFAULT 100,
    p_offset       INT DEFAULT 0,
    p_cliente      UUID DEFAULT NULL
)
RETURNS TABLE (
    producto_id        UUID,
    referencia         VARCHAR,
    nombre             VARCHAR,
    slug               VARCHAR,
    descripcion        TEXT,
    marca              VARCHAR,
    tipo               VARCHAR,
    categorias         TEXT[],
    etiqueta_energetica VARCHAR,
    destacado          BOOLEAN,
    precio_base        NUMERIC,
    precio_final       NUMERIC,
    descuento_pct      NUMERIC,
    descuento_origen   VARCHAR,
    moneda             CHAR,
    imagen_url         TEXT
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_cliente UUID;
BEGIN
    -- Un comercial puede consultar el catálogo con las condiciones de un
    -- cliente asignado (para crear pedidos en su nombre).
    IF p_cliente IS NOT NULL
       AND NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente)) THEN
        RAISE EXCEPTION 'Sin permiso para consultar las condiciones de ese cliente';
    END IF;

    IF fn_es_comercial() OR fn_es_admin() THEN
        v_cliente := p_cliente; -- NULL => precios base
    ELSE
        v_cliente := auth.uid();
        IF v_cliente IS NOT NULL
           AND NOT EXISTS (SELECT 1 FROM usuarios WHERE id = v_cliente AND rol = 'cliente' AND borrado = FALSE) THEN
            v_cliente := NULL;
        END IF;
    END IF;

    IF p_limite IS NULL OR p_limite <= 0 OR p_limite > 200 THEN p_limite := 200; END IF;
    IF p_offset IS NULL OR p_offset < 0 THEN p_offset := 0; END IF;

    RETURN QUERY
    SELECT
        v.producto_id,
        v.referencia,
        v.nombre,
        v.slug,
        v.descripcion,
        m.nombre,
        t.nombre,
        ARRAY(
            SELECT c2.nombre
            FROM producto_categoria pc2
            JOIN categorias c2 ON c2.id = pc2.categoria_id AND c2.borrado = FALSE
            WHERE pc2.producto_id = v.producto_id AND pc2.borrado = FALSE
            ORDER BY c2.orden, c2.nombre
        )::text[],
        v.etiqueta_energetica,
        p.destacado,
        v.precio,
        COALESCE(d.precio_final, v.precio),
        COALESCE(d.descuento_pct, 0),
        COALESCE(d.descuento_origen, 'ninguno'),
        v.moneda,
        (SELECT r.url FROM recursos r WHERE r.id = v.imagen_principal_id)
    FROM v_productos_precio_vigente v
    JOIN productos p ON p.id = v.producto_id
    LEFT JOIN marcas m ON m.id = p.marca_id
    LEFT JOIN tipos_producto t ON t.id = v.tipo_producto_id
    LEFT JOIN LATERAL fn_calcular_precio(v.producto_id, v_cliente) d ON TRUE
    WHERE v.precio IS NOT NULL
      AND (p_busqueda IS NULL
           OR v.nombre ILIKE '%' || p_busqueda || '%'
           OR v.referencia ILIKE '%' || p_busqueda || '%')
      AND (p_combustible IS NULL OR EXISTS (
            SELECT 1 FROM producto_categoria pc
            JOIN categorias c ON c.id = pc.categoria_id AND c.borrado = FALSE
            WHERE pc.producto_id = v.producto_id
              AND pc.borrado = FALSE
              AND c.combustible = p_combustible
          ))
      AND (p_categoria IS NULL OR EXISTS (
            SELECT 1 FROM producto_categoria pc
            WHERE pc.producto_id = v.producto_id
              AND pc.categoria_id = p_categoria
              AND pc.borrado = FALSE
          ))
      AND (p_marca IS NULL OR p.marca_id = p_marca)
    ORDER BY p.destacado DESC, v.nombre ASC
    LIMIT p_limite OFFSET p_offset;
END;
$$;

-- ---------------------------------------------------------------------------
-- 5. Permisos (mismos roles que pueden ejecutar fn_catalogo_usuario).
-- ---------------------------------------------------------------------------
GRANT EXECUTE ON FUNCTION fn_catalogo_usuario_v2(TEXT, TEXT, UUID, UUID, INTEGER, INTEGER, UUID)
TO anon, authenticated;


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0006_descuentos_combustible.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0006: Descuentos por combustible por cliente
--
-- Precedencia de descuentos (PRD §6): producto > combustible > general >
-- promoción de tienda (la promo gana si su porcentaje es mayor). El descuento
-- por combustible sustituye al general del cliente para TODOS los productos
-- de ese combustible (pellets/lena según las categorías del producto).
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. Tabla de descuentos por cliente/combustible (espejo de
--    descuentos_cliente_producto, 0001, con combustible en vez de producto).
--    Una fila con 0% es válida y SUSTITUYE al descuento general del cliente
--    para ese combustible.
-- ---------------------------------------------------------------------------
CREATE TABLE descuentos_cliente_combustible (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    cliente_id UUID NOT NULL REFERENCES usuarios(id) ON DELETE RESTRICT,
    combustible TEXT NOT NULL
        CHECK (combustible IN ('pellets', 'lena')),
    descuento_porcentaje NUMERIC(5,2) NOT NULL
        CHECK (descuento_porcentaje >= 0 AND descuento_porcentaje <= 100),
    fecha_inicio DATE NOT NULL DEFAULT fn_hoy(),
    fecha_fin DATE,
    creado_por UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    deleted_by UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    CONSTRAINT chk_descuento_combustible_fechas CHECK (fecha_fin IS NULL OR fecha_fin > fecha_inicio),
    CONSTRAINT chk_descuento_cliente_combustible_borrado
        CHECK ((borrado = FALSE AND deleted_at IS NULL) OR (borrado = TRUE AND deleted_at IS NOT NULL))
);
CREATE UNIQUE INDEX uq_descuentos_cliente_combustible_activo
    ON descuentos_cliente_combustible (cliente_id, combustible) WHERE borrado = FALSE;
CREATE INDEX ix_descuentos_cliente_combustible_cliente
    ON descuentos_cliente_combustible (cliente_id) WHERE borrado = FALSE;

-- Mismo validador que el descuento por producto: cliente activo con comercial.
CREATE TRIGGER trg_descuentos_cliente_combustible_validar
BEFORE INSERT OR UPDATE OF cliente_id ON descuentos_cliente_combustible
FOR EACH ROW EXECUTE FUNCTION fn_descuento_cliente_validar();

CREATE TRIGGER trg_descuentos_cliente_combustible_updated_at
BEFORE UPDATE ON descuentos_cliente_combustible
FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();

-- ---------------------------------------------------------------------------
-- 2. Vista de descuentos por combustible efectivos hoy (espejo de la vista
--    de producto; la usan las funciones SECURITY DEFINER).
-- ---------------------------------------------------------------------------
CREATE VIEW v_descuentos_cliente_combustible_vigentes AS
SELECT cliente_id, combustible, descuento_porcentaje, fecha_inicio
FROM descuentos_cliente_combustible
WHERE borrado = FALSE
  AND fecha_inicio <= fn_hoy()
  AND (fecha_fin IS NULL OR fecha_fin > fn_hoy());

-- ---------------------------------------------------------------------------
-- 3. RPCs de gestión (espejo de asignar/anular_descuento_cliente_producto,
--    0003): admin o comercial responsable. Con trazabilidad.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION asignar_descuento_cliente_combustible(
    p_cliente_id    UUID,
    p_combustible   TEXT,
    p_descuento_pct NUMERIC,
    p_fecha_fin     DATE DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_row UUID;
BEGIN
    IF p_combustible IS NULL OR p_combustible NOT IN ('pellets', 'lena') THEN
        RAISE EXCEPTION 'Combustible inválido';
    END IF;
    IF p_descuento_pct IS NULL OR p_descuento_pct < 0 OR p_descuento_pct > 100 THEN
        RAISE EXCEPTION 'Descuento fuera de rango';
    END IF;
    IF NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente_id)) THEN
        RAISE EXCEPTION 'Sin permiso para modificar descuentos de este cliente';
    END IF;
    IF p_fecha_fin IS NOT NULL AND p_fecha_fin <= fn_hoy() THEN
        RAISE EXCEPTION 'La fecha de fin debe ser futura';
    END IF;

    INSERT INTO descuentos_cliente_combustible (cliente_id, combustible, descuento_porcentaje, fecha_fin, creado_por)
    VALUES (p_cliente_id, p_combustible, round(p_descuento_pct, 2), p_fecha_fin, auth.uid())
    RETURNING id INTO v_row;

    INSERT INTO auditoria (tabla, registro_id, accion, realizado_por, datos_anteriores, datos_nuevos)
    VALUES ('descuentos_cliente_combustible', v_row, 'INSERT', auth.uid(), NULL,
            (SELECT to_jsonb(d) FROM descuentos_cliente_combustible d WHERE id = v_row));
END;
$$;

CREATE OR REPLACE FUNCTION anular_descuento_cliente_combustible(
    p_cliente_id  UUID,
    p_combustible TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_fila RECORD;
BEGIN
    IF p_combustible IS NULL OR p_combustible NOT IN ('pellets', 'lena') THEN
        RAISE EXCEPTION 'Combustible inválido';
    END IF;
    IF NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente_id)) THEN
        RAISE EXCEPTION 'Sin permiso para modificar descuentos de este cliente';
    END IF;

    -- Borrado lógico con trazabilidad: una entrada de auditoría por fila
    -- anulada, con el mismo formato que el RPC de asignar.
    FOR v_fila IN
        UPDATE descuentos_cliente_combustible
        SET borrado = TRUE, deleted_at = now(), deleted_by = auth.uid()
        WHERE cliente_id = p_cliente_id
          AND combustible = p_combustible
          AND borrado = FALSE
        RETURNING id, cliente_id, descuento_porcentaje
    LOOP
        INSERT INTO auditoria (tabla, registro_id, accion, realizado_por, datos_anteriores, datos_nuevos)
        VALUES ('descuentos_cliente_combustible', v_fila.id, 'DELETE', auth.uid(),
                jsonb_build_object(
                    'cliente_id', v_fila.cliente_id,
                    'combustible', p_combustible,
                    'descuento_porcentaje', v_fila.descuento_porcentaje
                ),
                (SELECT to_jsonb(d) FROM descuentos_cliente_combustible d WHERE id = v_fila.id));
    END LOOP;
END;
$$;

GRANT EXECUTE ON FUNCTION asignar_descuento_cliente_combustible(UUID, TEXT, NUMERIC, DATE) TO authenticated;
GRANT EXECUTE ON FUNCTION anular_descuento_cliente_combustible(UUID, TEXT) TO authenticated;

-- ---------------------------------------------------------------------------
-- 4. fn_calcular_precio (0003) + descuento por combustible.
--    Precedencia: producto > combustible > general > promoción (max).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_calcular_precio(p_producto UUID, p_cliente UUID DEFAULT NULL)
RETURNS TABLE (
    precio_base NUMERIC,
    descuento_pct NUMERIC,
    descuento_origen VARCHAR,
    precio_final NUMERIC
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_base   NUMERIC(12,2);
    v_gen    NUMERIC(5,2) := 0;
    v_esp    NUMERIC(5,2);
    v_comb   NUMERIC(5,2);
    v_promo  NUMERIC(5,2) := 0;
    v_disc   NUMERIC(5,2) := 0;
    v_origen VARCHAR(30) := 'ninguno';
    v_uid    UUID := auth.uid();
BEGIN
    IF p_cliente IS NOT NULL THEN
        IF NOT (fn_es_admin() OR p_cliente = v_uid OR fn_comercial_responsable(p_cliente)) THEN
            RAISE EXCEPTION 'Sin permiso para consultar las condiciones de ese cliente';
        END IF;
        IF NOT EXISTS (
            SELECT 1 FROM usuarios WHERE id = p_cliente AND rol = 'cliente' AND borrado = FALSE
        ) THEN
            RAISE EXCEPTION 'El cliente % no existe o no está activo', p_cliente;
        END IF;
    END IF;

    SELECT precio INTO v_base
    FROM v_productos_precio_vigente
    WHERE producto_id = p_producto;

    IF v_base IS NULL THEN
        RAISE EXCEPTION 'El producto % no está publicado o no tiene precio vigente', p_producto;
    END IF;

    IF p_cliente IS NOT NULL THEN
        SELECT descuento_porcentaje INTO v_gen
        FROM usuarios WHERE id = p_cliente;

        SELECT descuento_porcentaje INTO v_esp
        FROM v_descuentos_cliente_producto_vigentes
        WHERE cliente_id = p_cliente AND producto_id = p_producto;

        SELECT descuento_porcentaje INTO v_comb
        FROM v_descuentos_cliente_combustible_vigentes d
        WHERE d.cliente_id = p_cliente
          AND d.combustible = (
              SELECT c.combustible
              FROM producto_categoria pc
              JOIN categorias c ON c.id = pc.categoria_id AND c.borrado = FALSE
              WHERE pc.producto_id = p_producto
                AND pc.borrado = FALSE
                AND c.combustible IS NOT NULL
              ORDER BY c.orden, c.id
              LIMIT 1
          );

        SELECT COALESCE(MAX(descuento_porcentaje), 0) INTO v_promo
        FROM v_promociones_tienda_vigentes;

        IF v_esp IS NOT NULL THEN
            v_disc := v_esp;
            v_origen := 'cliente_producto';
        ELSIF v_comb IS NOT NULL THEN
            v_disc := v_comb;
            v_origen := 'cliente_combustible';
        ELSIF v_gen > 0 THEN
            v_disc := v_gen;
            v_origen := 'cliente_general';
        END IF;

        IF v_promo > v_disc THEN
            v_disc := v_promo;
            v_origen := 'promocion_tienda';
        END IF;
    END IF;

    precio_base := v_base;
    descuento_pct := v_disc;
    descuento_origen := v_origen;
    precio_final := round(v_base * (1 - v_disc / 100.0), 2);
    RETURN NEXT;
END;
$$;

-- ---------------------------------------------------------------------------
-- 5. RLS y permisos (equivalentes a los de descuentos_cliente_producto, 0002).
-- ---------------------------------------------------------------------------
ALTER TABLE descuentos_cliente_combustible ENABLE ROW LEVEL SECURITY;

CREATE POLICY pol_descuentos_combustible_select ON descuentos_cliente_combustible
    FOR SELECT
    USING (
        borrado = FALSE
        AND (
            fn_es_admin()
            OR cliente_id = auth.uid()
            OR (fn_es_comercial() AND fn_comercial_responsable(cliente_id))
        )
    );

CREATE POLICY pol_descuentos_combustible_insert ON descuentos_cliente_combustible
    FOR INSERT
    WITH CHECK (fn_es_admin() OR (fn_es_comercial() AND fn_comercial_responsable(cliente_id)));

CREATE POLICY pol_descuentos_combustible_update ON descuentos_cliente_combustible
    FOR UPDATE
    USING (fn_es_admin() OR (fn_es_comercial() AND fn_comercial_responsable(cliente_id)))
    WITH CHECK (fn_es_admin() OR (fn_es_comercial() AND fn_comercial_responsable(cliente_id)));

-- La vista solo la usan las funciones SECURITY DEFINER (igual que la de producto).
REVOKE ALL ON v_descuentos_cliente_combustible_vigentes FROM anon, authenticated;


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0007_proveedores.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0007: Modelo multi-empresa — proveedores
--
-- * Proveedores con productos asociados (productos.proveedor_id, opcional).
-- * Comerciales asociados a proveedores (habilitar/deshabilitar, admin).
-- * El catálogo y la ficha solo muestran productos cuyo proveedor esté
--   habilitado para el comercial del cliente (anónimo y admin ven todo).
-- * Los pedidos no mezclan proveedores: se validan en el servidor y el
--   proveedor se congela en el pedido al crearlo.
-- (DDL idempotente: permite re-aplicar tras un `migration repair`.)
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. Proveedores.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS proveedores (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    nombre VARCHAR(160) NOT NULL,
    nif VARCHAR(20),
    email VARCHAR(254),
    telefono VARCHAR(40),
    activo BOOLEAN NOT NULL DEFAULT TRUE,
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    deleted_by UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    CONSTRAINT chk_proveedores_borrado
        CHECK ((borrado = FALSE AND deleted_at IS NULL) OR (borrado = TRUE AND deleted_at IS NOT NULL))
);
CREATE UNIQUE INDEX IF NOT EXISTS uq_proveedores_nombre_activo ON proveedores (lower(nombre)) WHERE borrado = FALSE;

DROP TRIGGER IF EXISTS trg_proveedores_updated_at ON proveedores;
CREATE TRIGGER trg_proveedores_updated_at
BEFORE UPDATE ON proveedores
FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();

-- ---------------------------------------------------------------------------
-- 2. Productos asociados a proveedor (NULL = sin proveedor).
-- ---------------------------------------------------------------------------
ALTER TABLE productos
    ADD COLUMN IF NOT EXISTS proveedor_id UUID REFERENCES proveedores(id) ON DELETE RESTRICT;
CREATE INDEX IF NOT EXISTS ix_productos_proveedor
    ON productos (proveedor_id) WHERE borrado = FALSE AND activo = TRUE;

-- ---------------------------------------------------------------------------
-- 3. Asignación comercial ↔ proveedor (sin borrado: desasignar = DELETE;
--    habilitar/deshabilitar = UPDATE habilitado).
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS comercial_proveedor (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    comercial_id UUID NOT NULL REFERENCES usuarios(id) ON DELETE CASCADE,
    proveedor_id UUID NOT NULL REFERENCES proveedores(id) ON DELETE CASCADE,
    habilitado BOOLEAN NOT NULL DEFAULT TRUE,
    creado_por UUID REFERENCES usuarios(id) ON DELETE SET NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT uq_comercial_proveedor UNIQUE (comercial_id, proveedor_id)
);

DROP TRIGGER IF EXISTS trg_comercial_proveedor_updated_at ON comercial_proveedor;
CREATE TRIGGER trg_comercial_proveedor_updated_at
BEFORE UPDATE ON comercial_proveedor
FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();

-- ---------------------------------------------------------------------------
-- 4. El pedido congela su proveedor al crearse.
-- ---------------------------------------------------------------------------
ALTER TABLE pedidos
    ADD COLUMN IF NOT EXISTS proveedor_id UUID REFERENCES proveedores(id) ON DELETE RESTRICT;

-- ---------------------------------------------------------------------------
-- 5. RLS (patrón 0002).
-- ---------------------------------------------------------------------------
ALTER TABLE proveedores ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS pol_proveedores_select ON proveedores;
CREATE POLICY pol_proveedores_select ON proveedores
    FOR SELECT
    USING (
        borrado = FALSE
        AND (fn_es_admin() OR (auth.uid() IS NOT NULL AND activo = TRUE))
    );

DROP POLICY IF EXISTS pol_proveedores_insert ON proveedores;
CREATE POLICY pol_proveedores_insert ON proveedores
    FOR INSERT WITH CHECK (fn_es_admin());

DROP POLICY IF EXISTS pol_proveedores_update ON proveedores;
CREATE POLICY pol_proveedores_update ON proveedores
    FOR UPDATE
    USING (fn_es_admin())
    WITH CHECK (fn_es_admin());

DROP POLICY IF EXISTS pol_proveedores_delete ON proveedores;
CREATE POLICY pol_proveedores_delete ON proveedores
    FOR DELETE USING (fn_es_admin());

ALTER TABLE comercial_proveedor ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS pol_comercial_proveedor_select ON comercial_proveedor;
CREATE POLICY pol_comercial_proveedor_select ON comercial_proveedor
    FOR SELECT
    USING (fn_es_admin() OR comercial_id = auth.uid());

DROP POLICY IF EXISTS pol_comercial_proveedor_insert ON comercial_proveedor;
CREATE POLICY pol_comercial_proveedor_insert ON comercial_proveedor
    FOR INSERT WITH CHECK (fn_es_admin());

DROP POLICY IF EXISTS pol_comercial_proveedor_update ON comercial_proveedor;
CREATE POLICY pol_comercial_proveedor_update ON comercial_proveedor
    FOR UPDATE
    USING (fn_es_admin())
    WITH CHECK (fn_es_admin());

DROP POLICY IF EXISTS pol_comercial_proveedor_delete ON comercial_proveedor;
CREATE POLICY pol_comercial_proveedor_delete ON comercial_proveedor
    FOR DELETE USING (fn_es_admin());

-- ---------------------------------------------------------------------------
-- 6. Funciones admin (SECURITY DEFINER, validan fn_es_admin(), con auditoría).
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION crear_proveedor(
    p_nombre   VARCHAR DEFAULT NULL,
    p_nif      VARCHAR DEFAULT NULL,
    p_email    VARCHAR DEFAULT NULL,
    p_telefono VARCHAR DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_id UUID;
BEGIN
    IF NOT fn_es_admin() THEN
        RAISE EXCEPTION 'Solo un administrador puede crear proveedores';
    END IF;
    IF p_nombre IS NULL OR btrim(p_nombre) = '' THEN
        RAISE EXCEPTION 'El nombre es obligatorio';
    END IF;

    INSERT INTO proveedores (nombre, nif, email, telefono)
    VALUES (p_nombre, p_nif, p_email, p_telefono)
    RETURNING id INTO v_id;

    INSERT INTO auditoria (tabla, registro_id, accion, realizado_por, datos_anteriores, datos_nuevos)
    VALUES ('proveedores', v_id, 'INSERT', auth.uid(), NULL,
            (SELECT to_jsonb(p) FROM proveedores p WHERE id = v_id));

    RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION actualizar_proveedor(
    p_proveedor UUID,
    p_nombre    VARCHAR DEFAULT NULL,
    p_nif       VARCHAR DEFAULT NULL,
    p_email     VARCHAR DEFAULT NULL,
    p_telefono  VARCHAR DEFAULT NULL,
    p_activo    BOOLEAN DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_antes JSONB;
BEGIN
    IF NOT fn_es_admin() THEN
        RAISE EXCEPTION 'Solo un administrador puede actualizar proveedores';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM proveedores WHERE id = p_proveedor AND borrado = FALSE) THEN
        RAISE EXCEPTION 'Proveedor no encontrado';
    END IF;
    IF p_nombre IS NOT NULL AND btrim(p_nombre) = '' THEN
        RAISE EXCEPTION 'El nombre no puede quedar vacío';
    END IF;

    SELECT to_jsonb(p) INTO v_antes FROM proveedores p WHERE id = p_proveedor;

    -- NULL = sin cambio; cadena vacía = limpiar el campo (el nombre no puede
    -- vaciarse, ya validado, y mantiene COALESCE).
    UPDATE proveedores
    SET nombre    = COALESCE(p_nombre, nombre),
        nif       = CASE WHEN p_nif IS NULL THEN nif ELSE NULLIF(btrim(p_nif), '') END,
        email     = CASE WHEN p_email IS NULL THEN email ELSE NULLIF(btrim(p_email), '') END,
        telefono  = CASE WHEN p_telefono IS NULL THEN telefono ELSE NULLIF(btrim(p_telefono), '') END,
        activo    = COALESCE(p_activo, activo)
    WHERE id = p_proveedor;

    INSERT INTO auditoria (tabla, registro_id, accion, realizado_por, datos_anteriores, datos_nuevos)
    VALUES ('proveedores', p_proveedor, 'UPDATE', auth.uid(), v_antes,
            (SELECT to_jsonb(p) FROM proveedores p WHERE id = p_proveedor));
END;
$$;

CREATE OR REPLACE FUNCTION asignar_proveedor_comercial(p_comercial UUID, p_proveedor UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_row UUID;
BEGIN
    IF NOT fn_es_admin() THEN
        RAISE EXCEPTION 'Solo un administrador puede asignar proveedores';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM usuarios WHERE id = p_comercial AND rol = 'comercial' AND borrado = FALSE
    ) THEN
        RAISE EXCEPTION 'El usuario no es un comercial activo';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM proveedores WHERE id = p_proveedor AND activo = TRUE AND borrado = FALSE
    ) THEN
        RAISE EXCEPTION 'El proveedor no existe o no está activo';
    END IF;

    INSERT INTO comercial_proveedor (comercial_id, proveedor_id, creado_por)
    VALUES (p_comercial, p_proveedor, auth.uid())
    ON CONFLICT (comercial_id, proveedor_id) DO NOTHING;

    SELECT id INTO v_row FROM comercial_proveedor
    WHERE comercial_id = p_comercial AND proveedor_id = p_proveedor;

    INSERT INTO auditoria (tabla, registro_id, accion, realizado_por, datos_anteriores, datos_nuevos)
    VALUES ('comercial_proveedor', v_row, 'asignar', auth.uid(), NULL,
            (SELECT to_jsonb(cp) FROM comercial_proveedor cp WHERE id = v_row));
END;
$$;

CREATE OR REPLACE FUNCTION desasignar_proveedor_comercial(p_comercial UUID, p_proveedor UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_row   UUID;
    v_antes JSONB;
BEGIN
    IF NOT fn_es_admin() THEN
        RAISE EXCEPTION 'Solo un administrador puede desasignar proveedores';
    END IF;

    SELECT id, to_jsonb(cp) INTO v_row, v_antes
    FROM comercial_proveedor cp
    WHERE comercial_id = p_comercial AND proveedor_id = p_proveedor;

    DELETE FROM comercial_proveedor
    WHERE comercial_id = p_comercial AND proveedor_id = p_proveedor;

    IF v_row IS NOT NULL THEN
        INSERT INTO auditoria (tabla, registro_id, accion, realizado_por, datos_anteriores, datos_nuevos)
        VALUES ('comercial_proveedor', v_row, 'DELETE', auth.uid(), v_antes, NULL);
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION habilitar_proveedor_comercial(
    p_comercial  UUID,
    p_proveedor  UUID,
    p_habilitado BOOLEAN
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_row   UUID;
    v_antes JSONB;
BEGIN
    IF NOT fn_es_admin() THEN
        RAISE EXCEPTION 'Solo un administrador puede habilitar proveedores';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM proveedores WHERE id = p_proveedor AND activo = TRUE AND borrado = FALSE
    ) THEN
        RAISE EXCEPTION 'El proveedor no existe o no está activo';
    END IF;

    SELECT id, to_jsonb(cp) INTO v_row, v_antes
    FROM comercial_proveedor cp
    WHERE comercial_id = p_comercial AND proveedor_id = p_proveedor;

    IF v_row IS NULL THEN
        RAISE EXCEPTION 'Asignación inexistente';
    END IF;

    UPDATE comercial_proveedor SET habilitado = p_habilitado WHERE id = v_row;

    INSERT INTO auditoria (tabla, registro_id, accion, realizado_por, datos_anteriores, datos_nuevos)
    VALUES ('comercial_proveedor', v_row, 'UPDATE', auth.uid(), v_antes,
            (SELECT to_jsonb(cp) FROM comercial_proveedor cp WHERE id = v_row));
END;
$$;

GRANT EXECUTE ON FUNCTION crear_proveedor(VARCHAR, VARCHAR, VARCHAR, VARCHAR) TO authenticated;
GRANT EXECUTE ON FUNCTION actualizar_proveedor(UUID, VARCHAR, VARCHAR, VARCHAR, VARCHAR, BOOLEAN) TO authenticated;
GRANT EXECUTE ON FUNCTION asignar_proveedor_comercial(UUID, UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION desasignar_proveedor_comercial(UUID, UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION habilitar_proveedor_comercial(UUID, UUID, BOOLEAN) TO authenticated;

-- ---------------------------------------------------------------------------
-- 7. Catálogo: fn_catalogo_usuario_v2 (0005) + proveedor y visibilidad.
--    Anónimo y admin ven todo lo publicado; cliente/comercial ven solo los
--    productos sin proveedor o con proveedor habilitado para su comercial.
--    (DROP primero: CREATE OR REPLACE no permite cambiar el tipo de retorno.)
-- ---------------------------------------------------------------------------
DROP FUNCTION IF EXISTS fn_catalogo_usuario_v2(TEXT, TEXT, UUID, UUID, INTEGER, INTEGER, UUID);

CREATE OR REPLACE FUNCTION fn_catalogo_usuario_v2(
    p_busqueda     TEXT DEFAULT NULL,
    p_combustible  TEXT DEFAULT NULL,
    p_categoria    UUID DEFAULT NULL,
    p_marca        UUID DEFAULT NULL,
    p_limite       INT DEFAULT 100,
    p_offset       INT DEFAULT 0,
    p_cliente      UUID DEFAULT NULL
)
RETURNS TABLE (
    producto_id        UUID,
    referencia         VARCHAR,
    nombre             VARCHAR,
    slug               VARCHAR,
    descripcion        TEXT,
    marca              VARCHAR,
    tipo               VARCHAR,
    categorias         TEXT[],
    etiqueta_energetica VARCHAR,
    destacado          BOOLEAN,
    precio_base        NUMERIC,
    precio_final       NUMERIC,
    descuento_pct      NUMERIC,
    descuento_origen   VARCHAR,
    moneda             CHAR,
    imagen_url         TEXT,
    proveedor_id       UUID,
    proveedor_nombre   VARCHAR
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_cliente   UUID;
    v_comercial UUID;
    v_todo      BOOLEAN := FALSE;
BEGIN
    -- Un comercial puede consultar el catálogo con las condiciones de un
    -- cliente asignado (para crear pedidos en su nombre).
    IF p_cliente IS NOT NULL
       AND NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente)) THEN
        RAISE EXCEPTION 'Sin permiso para consultar las condiciones de ese cliente';
    END IF;

    IF fn_es_comercial() OR fn_es_admin() THEN
        v_cliente := p_cliente; -- NULL => precios base
    ELSE
        v_cliente := auth.uid();
        IF v_cliente IS NOT NULL
           AND NOT EXISTS (SELECT 1 FROM usuarios WHERE id = v_cliente AND rol = 'cliente' AND borrado = FALSE) THEN
            v_cliente := NULL;
        END IF;
    END IF;

    -- Visibilidad por proveedor: anónimo y admin sin cliente objetivo ven
    -- todo (v_todo); cliente → su id_comercial; comercial → él mismo;
    -- admin con p_cliente → el id_comercial de ese cliente. Si el comercial
    -- efectivo es NULL, solo se ven productos sin proveedor asignado.
    IF auth.uid() IS NULL OR (fn_es_admin() AND v_cliente IS NULL) THEN
        v_todo := TRUE;
        v_comercial := NULL;
    ELSIF v_cliente IS NOT NULL THEN
        SELECT id_comercial INTO v_comercial FROM usuarios WHERE id = v_cliente;
    ELSIF fn_es_comercial() THEN
        v_comercial := auth.uid();
    ELSE
        v_comercial := NULL;
    END IF;

    IF p_limite IS NULL OR p_limite <= 0 OR p_limite > 2000 THEN p_limite := 2000; END IF;
    IF p_offset IS NULL OR p_offset < 0 THEN p_offset := 0; END IF;

    RETURN QUERY
    SELECT
        v.producto_id,
        v.referencia,
        v.nombre,
        v.slug,
        v.descripcion,
        m.nombre,
        t.nombre,
        ARRAY(
            SELECT c2.nombre
            FROM producto_categoria pc2
            JOIN categorias c2 ON c2.id = pc2.categoria_id AND c2.borrado = FALSE
            WHERE pc2.producto_id = v.producto_id AND pc2.borrado = FALSE
            ORDER BY c2.orden, c2.nombre
        )::text[],
        v.etiqueta_energetica,
        p.destacado,
        v.precio,
        COALESCE(d.precio_final, v.precio),
        COALESCE(d.descuento_pct, 0),
        COALESCE(d.descuento_origen, 'ninguno'),
        v.moneda,
        (SELECT r.url FROM recursos r WHERE r.id = v.imagen_principal_id),
        p.proveedor_id,
        pr.nombre
    FROM v_productos_precio_vigente v
    JOIN productos p ON p.id = v.producto_id
    LEFT JOIN marcas m ON m.id = p.marca_id
    LEFT JOIN tipos_producto t ON t.id = v.tipo_producto_id
    LEFT JOIN proveedores pr ON pr.id = p.proveedor_id AND pr.activo = TRUE AND pr.borrado = FALSE
    LEFT JOIN LATERAL fn_calcular_precio(v.producto_id, v_cliente) d ON TRUE
    WHERE v.precio IS NOT NULL
      AND (p_busqueda IS NULL
           OR v.nombre ILIKE '%' || p_busqueda || '%'
           OR v.referencia ILIKE '%' || p_busqueda || '%')
      AND (p_combustible IS NULL OR EXISTS (
            SELECT 1 FROM producto_categoria pc
            JOIN categorias c ON c.id = pc.categoria_id AND c.borrado = FALSE
            WHERE pc.producto_id = v.producto_id
              AND pc.borrado = FALSE
              AND c.combustible = p_combustible
          ))
      AND (p_categoria IS NULL OR EXISTS (
            SELECT 1 FROM producto_categoria pc
            WHERE pc.producto_id = v.producto_id
              AND pc.categoria_id = p_categoria
              AND pc.borrado = FALSE
          ))
      AND (p_marca IS NULL OR p.marca_id = p_marca)
      AND (p.proveedor_id IS NULL
           OR (
               EXISTS (
                   SELECT 1 FROM proveedores prv
                   WHERE prv.id = p.proveedor_id
                     AND prv.activo = TRUE
                     AND prv.borrado = FALSE
               )
               AND (
                   v_todo
                   OR (v_comercial IS NOT NULL AND EXISTS (
                       SELECT 1 FROM comercial_proveedor cp
                       WHERE cp.comercial_id = v_comercial
                         AND cp.proveedor_id = p.proveedor_id
                         AND cp.habilitado
                   ))
               )
           ))
    ORDER BY p.destacado DESC, v.nombre ASC
    LIMIT p_limite OFFSET p_offset;
END;
$$;

GRANT EXECUTE ON FUNCTION fn_catalogo_usuario_v2(TEXT, TEXT, UUID, UUID, INTEGER, INTEGER, UUID)
TO anon, authenticated;

-- ---------------------------------------------------------------------------
-- 8. Ficha de producto: fn_producto_detalle (0003) + proveedor y visibilidad.
--    (DROP primero: CREATE OR REPLACE no permite cambiar el tipo de retorno.)
-- ---------------------------------------------------------------------------
DROP FUNCTION IF EXISTS fn_producto_detalle(UUID, UUID);

CREATE OR REPLACE FUNCTION fn_producto_detalle(p_producto UUID, p_cliente UUID DEFAULT NULL)
RETURNS TABLE (
    producto_id         UUID,
    referencia          VARCHAR,
    nombre              VARCHAR,
    slug                VARCHAR,
    descripcion         TEXT,
    marca               VARCHAR,
    tipo                VARCHAR,
    categorias          TEXT[],
    etiqueta_energetica VARCHAR,
    destacado           BOOLEAN,
    precio_base         NUMERIC,
    precio_final        NUMERIC,
    descuento_pct       NUMERIC,
    descuento_origen    VARCHAR,
    moneda              CHAR,
    imagen_url          TEXT,
    plano_url           TEXT,
    caracteristicas     JSONB,
    galeria             JSONB,
    proveedor_id        UUID,
    proveedor_nombre    VARCHAR
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_cliente   UUID;
    v_comercial UUID;
    v_proveedor UUID;
    v_todo      BOOLEAN := FALSE;
BEGIN
    IF NOT (fn_es_admin() OR EXISTS (
        SELECT 1 FROM productos WHERE id = p_producto AND borrado = FALSE AND activo = TRUE
    )) THEN
        RETURN; -- sin filas: producto no publicado
    END IF;

    IF p_cliente IS NOT NULL
       AND NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente)) THEN
        RAISE EXCEPTION 'Sin permiso para consultar las condiciones de ese cliente';
    END IF;

    IF fn_es_comercial() OR fn_es_admin() THEN
        v_cliente := p_cliente;
    ELSE
        v_cliente := auth.uid();
    END IF;

    -- Visibilidad por proveedor: anónimo y admin sin cliente objetivo ven
    -- todo; cliente → su id_comercial; comercial → él mismo; admin con
    -- p_cliente → el id_comercial de ese cliente. El proveedor debe estar
    -- activo y no borrado; si el comercial efectivo es NULL o no lo tiene
    -- habilitado, el producto no está disponible.
    SELECT pr.proveedor_id INTO v_proveedor FROM productos pr WHERE pr.id = p_producto;
    IF v_proveedor IS NOT NULL THEN
        IF NOT EXISTS (
            SELECT 1 FROM proveedores prv
            WHERE prv.id = v_proveedor AND prv.activo = TRUE AND prv.borrado = FALSE
        ) THEN
            RAISE EXCEPTION 'Producto no disponible';
        END IF;

        IF auth.uid() IS NULL OR (fn_es_admin() AND v_cliente IS NULL) THEN
            v_todo := TRUE;
        ELSIF v_cliente IS NOT NULL THEN
            SELECT id_comercial INTO v_comercial FROM usuarios WHERE id = v_cliente;
        ELSIF fn_es_comercial() THEN
            v_comercial := auth.uid();
        ELSE
            v_comercial := NULL;
        END IF;

        IF NOT v_todo AND (v_comercial IS NULL OR NOT EXISTS (
            SELECT 1 FROM comercial_proveedor cp
            WHERE cp.comercial_id = v_comercial
              AND cp.proveedor_id = v_proveedor
              AND cp.habilitado
        )) THEN
            RAISE EXCEPTION 'Producto no disponible';
        END IF;
    END IF;

    RETURN QUERY
    SELECT
        v.producto_id,
        v.referencia,
        v.nombre,
        v.slug,
        v.descripcion,
        m.nombre,
        t.nombre,
        ARRAY(
            SELECT c2.nombre
            FROM producto_categoria pc2
            JOIN categorias c2 ON c2.id = pc2.categoria_id AND c2.borrado = FALSE
            WHERE pc2.producto_id = v.producto_id AND pc2.borrado = FALSE
            ORDER BY c2.orden, c2.nombre
        )::text[],
        v.etiqueta_energetica,
        p.destacado,
        v.precio,
        COALESCE(d.precio_final, v.precio),
        COALESCE(d.descuento_pct, 0),
        COALESCE(d.descuento_origen, 'ninguno'),
        v.moneda,
        (SELECT r.url FROM recursos r WHERE r.id = v.imagen_principal_id),
        (SELECT r.url FROM recursos r WHERE r.id = v.imagen_plano_id),
        (
            SELECT COALESCE(jsonb_agg(j), '[]'::jsonb)
            FROM (
                SELECT jsonb_build_object(
                    'clave',  c.clave,
                    'nombre', c.nombre,
                    'unidad', c.unidad,
                    'grupo',  c.grupo,
                    'orden',  c.orden,
                    'valor',  CASE c.tipo_dato
                        WHEN 'texto'    THEN to_jsonb(pcv.valor_texto)
                        WHEN 'numero'   THEN to_jsonb(pcv.valor_numero)
                        WHEN 'booleano' THEN to_jsonb(pcv.valor_booleano)
                    END
                ) AS j
                FROM producto_caracteristica pcv
                JOIN caracteristicas c ON c.id = pcv.caracteristica_id
                WHERE pcv.producto_id = v.producto_id
                  AND pcv.borrado = FALSE AND c.borrado = FALSE
                ORDER BY c.grupo, c.orden, c.nombre
            ) x
        ),
        (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'url', r.url, 'alt', r.texto_alternativo,
                    'tipo', pr.tipo_en_producto, 'orden', pr.orden
                ) ORDER BY pr.orden
            ), '[]'::jsonb)
            FROM producto_recurso pr
            JOIN recursos r ON r.id = pr.recurso_id
            WHERE pr.producto_id = v.producto_id
              AND pr.borrado = FALSE AND r.borrado = FALSE
        ),
        p.proveedor_id,
        pr.nombre
    FROM v_productos_precio_vigente v
    JOIN productos p ON p.id = v.producto_id
    LEFT JOIN marcas m ON m.id = p.marca_id
    LEFT JOIN tipos_producto t ON t.id = v.tipo_producto_id
    LEFT JOIN proveedores pr ON pr.id = p.proveedor_id
    LEFT JOIN LATERAL fn_calcular_precio(v.producto_id, v_cliente) d ON TRUE
    WHERE v.producto_id = p_producto;
END;
$$;

GRANT EXECUTE ON FUNCTION fn_producto_detalle(UUID, UUID) TO anon, authenticated;

-- ---------------------------------------------------------------------------
-- 9. Crear pedido: sin mezcla de proveedores y con el proveedor habilitado
--    para el comercial del cliente. El proveedor se congela en el pedido.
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

    -- Un solo proveedor por pedido (los productos sin proveedor no cuentan).
    IF p_lineas IS NOT NULL THEN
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

    -- El proveedor debe existir, estar activo y habilitado para el comercial
    -- del cliente; sin comercial asignado no se admiten líneas con proveedor.
    IF v_proveedor IS NOT NULL THEN
        IF NOT EXISTS (
            SELECT 1 FROM proveedores prv
            WHERE prv.id = v_proveedor AND prv.activo = TRUE AND prv.borrado = FALSE
        ) THEN
            RAISE EXCEPTION 'El proveedor no está disponible';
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
        v_uid,
        (SELECT id_comercial FROM usuarios WHERE id = v_cliente),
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
-- 10. Editar pedido: misma validación de proveedor único y habilitado;
--     el pedido conserva su proveedor_id congelado.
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
    IF p_lineas IS NOT NULL THEN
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

        SELECT id_comercial INTO v_comercial FROM usuarios WHERE id = v_pedido.cliente_id;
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
    -- cambiarlo (solo rellenarlo si el pedido aún no lo tenía).
    IF v_pedido.proveedor_id IS NOT NULL AND v_proveedor IS DISTINCT FROM v_pedido.proveedor_id THEN
        RAISE EXCEPTION 'No se puede cambiar el proveedor del pedido';
    END IF;
    IF v_pedido.proveedor_id IS NULL AND v_proveedor IS NOT NULL THEN
        UPDATE pedidos SET proveedor_id = v_proveedor WHERE id = p_pedido;
    END IF;

    PERFORM set_config('app.nota_estado', 'Pedido editado', true);

    UPDATE pedidos
    SET observaciones = COALESCE(p_observaciones, observaciones)
    WHERE id = p_pedido;

    DELETE FROM pedido_lineas WHERE pedido_id = p_pedido; -- auditado por trigger

    INSERT INTO pedido_lineas (
        pedido_id, producto_id, referencia_producto, nombre_producto, cantidad,
        precio_unitario, descuento_porcentaje, descuento_origen, descuento_importe,
        iva_porcentaje, base_imponible, cuota_iva, total_linea
    )
    SELECT p_pedido, l.* FROM fn_calcular_lineas(v_pedido.cliente_id, p_lineas) l;
END;
$$;


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0008_pedido_lineas_origen_combustible.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0008: admite 'cliente_combustible' en pedido_lineas.descuento_origen
--
-- La migración 0006 añadió el origen de descuento por combustible, pero el
-- CHECK de pedido_lineas (0001) no lo incluía: crear un pedido con un
-- descuento por combustible fallaba al insertar las líneas congeladas.
-- ============================================================================

ALTER TABLE pedido_lineas
    DROP CONSTRAINT IF EXISTS pedido_lineas_descuento_origen_check;

ALTER TABLE pedido_lineas
    ADD CONSTRAINT chk_pedido_lineas_descuento_origen
        CHECK (descuento_origen IN (
            'ninguno',
            'cliente_general',
            'cliente_producto',
            'cliente_combustible',
            'promocion_tienda',
            'ajuste_comercial'
        ));


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0009_datos_precios.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0009: Datos técnicos flexibles (JSONB) + precios de transporte
--
-- * productos.datos: JSONB libre para "Datos técnicos" — array de grupos con
--   filas arbitrarias (clave/nombre/valor/unidad).
-- * producto_precios_transporte: camión / palet / franquicia por producto.
-- * Se exponen en la ficha (datos + precios) y los precios de transporte
--   también en el catálogo.
-- * Migra las características existentes de las estufas a productos.datos
--   (idempotente: solo productos con datos = '[]').
-- (DDL idempotente, estilo 0007: IF NOT EXISTS / DROP IF EXISTS.)
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. Columna flexible de datos técnicos.
-- ---------------------------------------------------------------------------
ALTER TABLE productos
    ADD COLUMN IF NOT EXISTS datos JSONB NOT NULL DEFAULT '[]'::jsonb;

-- ---------------------------------------------------------------------------
-- 2. Precios de transporte por producto.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS producto_precios_transporte (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    producto_id UUID NOT NULL REFERENCES productos(id) ON DELETE CASCADE,
    transporte VARCHAR(20) NOT NULL
        CHECK (transporte IN ('camion', 'palet', 'franquicia')),
    precio NUMERIC(12,2) NOT NULL CHECK (precio >= 0),
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS uq_precios_transporte_activo
    ON producto_precios_transporte (producto_id, transporte) WHERE borrado = FALSE;
CREATE INDEX IF NOT EXISTS ix_ppt_producto
    ON producto_precios_transporte (producto_id) WHERE borrado = FALSE;

DROP TRIGGER IF EXISTS trg_producto_precios_transporte_updated_at ON producto_precios_transporte;
CREATE TRIGGER trg_producto_precios_transporte_updated_at
BEFORE UPDATE ON producto_precios_transporte
FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();

ALTER TABLE producto_precios_transporte ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS pol_precios_transporte_select ON producto_precios_transporte;
CREATE POLICY pol_precios_transporte_select ON producto_precios_transporte
    FOR SELECT
    USING (borrado = FALSE AND (fn_es_admin() OR auth.uid() IS NOT NULL));

DROP POLICY IF EXISTS pol_precios_transporte_insert ON producto_precios_transporte;
CREATE POLICY pol_precios_transporte_insert ON producto_precios_transporte
    FOR INSERT WITH CHECK (fn_es_admin());

DROP POLICY IF EXISTS pol_precios_transporte_update ON producto_precios_transporte;
CREATE POLICY pol_precios_transporte_update ON producto_precios_transporte
    FOR UPDATE
    USING (fn_es_admin())
    WITH CHECK (fn_es_admin());

DROP POLICY IF EXISTS pol_precios_transporte_delete ON producto_precios_transporte;
CREATE POLICY pol_precios_transporte_delete ON producto_precios_transporte
    FOR DELETE USING (fn_es_admin());

-- ---------------------------------------------------------------------------
-- 3. Vista de precios de transporte vigentes (una fila por producto).
-- ---------------------------------------------------------------------------
DROP VIEW IF EXISTS v_precios_transporte;
CREATE VIEW v_precios_transporte AS
SELECT producto_id,
       MAX(precio) FILTER (WHERE transporte = 'camion')     AS camion,
       MAX(precio) FILTER (WHERE transporte = 'palet')      AS palet,
       MAX(precio) FILTER (WHERE transporte = 'franquicia') AS franquicia
FROM producto_precios_transporte
WHERE borrado = FALSE
GROUP BY producto_id;

-- ---------------------------------------------------------------------------
-- 4. Migración de las características existentes a productos.datos.
--    Contrato: [{"grupo":"Datos técnicos","filas":[{"clave":...,"nombre":...,
--    "valor":...,"unidad":...}]}] — valores como número/string/booleano según
--    el tipo; 'unidad' presente siempre (null JSON si no tiene).
--    Idempotente: solo toca productos cuyo datos sigue vacío.
-- ---------------------------------------------------------------------------
UPDATE productos p
SET datos = COALESCE((
    SELECT jsonb_agg(
        jsonb_build_object('grupo', x.grupo, 'filas', x.filas)
        ORDER BY x.orden_min
    )
    FROM (
        SELECT
            c.grupo,
            MIN(c.orden) AS orden_min,
            jsonb_agg(
                jsonb_build_object(
                    'clave',  c.clave,
                    'nombre', c.nombre,
                    'unidad', to_jsonb(c.unidad),
                    'valor',  CASE c.tipo_dato
                        WHEN 'texto'    THEN to_jsonb(pc.valor_texto)
                        WHEN 'numero'   THEN to_jsonb(pc.valor_numero)
                        WHEN 'booleano' THEN to_jsonb(pc.valor_booleano)
                    END
                )
                ORDER BY c.orden, c.nombre
            ) AS filas
        FROM producto_caracteristica pc
        JOIN caracteristicas c ON c.id = pc.caracteristica_id
        WHERE pc.producto_id = p.id
          AND pc.borrado = FALSE
          AND c.borrado = FALSE
        GROUP BY c.grupo
    ) x
), '[]'::jsonb)
WHERE p.datos = '[]'::jsonb;

-- ---------------------------------------------------------------------------
-- 5. Ficha de producto (0007) + datos y precios de transporte.
--    (DROP primero: CREATE OR REPLACE no permite cambiar el tipo de retorno.)
-- ---------------------------------------------------------------------------
DROP FUNCTION IF EXISTS fn_producto_detalle(UUID, UUID);

CREATE OR REPLACE FUNCTION fn_producto_detalle(p_producto UUID, p_cliente UUID DEFAULT NULL)
RETURNS TABLE (
    producto_id         UUID,
    referencia          VARCHAR,
    nombre              VARCHAR,
    slug                VARCHAR,
    descripcion         TEXT,
    marca               VARCHAR,
    tipo                VARCHAR,
    categorias          TEXT[],
    etiqueta_energetica VARCHAR,
    destacado           BOOLEAN,
    precio_base         NUMERIC,
    precio_final        NUMERIC,
    descuento_pct       NUMERIC,
    descuento_origen    VARCHAR,
    moneda              CHAR,
    imagen_url          TEXT,
    plano_url           TEXT,
    caracteristicas     JSONB,
    galeria             JSONB,
    proveedor_id        UUID,
    proveedor_nombre    VARCHAR,
    datos               JSONB,
    precios_transporte  JSONB
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_cliente   UUID;
    v_comercial UUID;
    v_proveedor UUID;
    v_todo      BOOLEAN := FALSE;
BEGIN
    IF NOT (fn_es_admin() OR EXISTS (
        SELECT 1 FROM productos WHERE id = p_producto AND borrado = FALSE AND activo = TRUE
    )) THEN
        RETURN; -- sin filas: producto no publicado
    END IF;

    IF p_cliente IS NOT NULL
       AND NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente)) THEN
        RAISE EXCEPTION 'Sin permiso para consultar las condiciones de ese cliente';
    END IF;

    IF fn_es_comercial() OR fn_es_admin() THEN
        v_cliente := p_cliente;
    ELSE
        v_cliente := auth.uid();
    END IF;

    -- Visibilidad por proveedor: anónimo y admin sin cliente objetivo ven
    -- todo; cliente → su id_comercial; comercial → él mismo; admin con
    -- p_cliente → el id_comercial de ese cliente. El proveedor debe estar
    -- activo y no borrado; si el comercial efectivo es NULL o no lo tiene
    -- habilitado, el producto no está disponible.
    SELECT pr.proveedor_id INTO v_proveedor FROM productos pr WHERE pr.id = p_producto;
    IF v_proveedor IS NOT NULL THEN
        IF NOT EXISTS (
            SELECT 1 FROM proveedores prv
            WHERE prv.id = v_proveedor AND prv.activo = TRUE AND prv.borrado = FALSE
        ) THEN
            RAISE EXCEPTION 'Producto no disponible';
        END IF;

        IF auth.uid() IS NULL OR (fn_es_admin() AND v_cliente IS NULL) THEN
            v_todo := TRUE;
        ELSIF v_cliente IS NOT NULL THEN
            SELECT id_comercial INTO v_comercial FROM usuarios WHERE id = v_cliente;
        ELSIF fn_es_comercial() THEN
            v_comercial := auth.uid();
        ELSE
            v_comercial := NULL;
        END IF;

        IF NOT v_todo AND (v_comercial IS NULL OR NOT EXISTS (
            SELECT 1 FROM comercial_proveedor cp
            WHERE cp.comercial_id = v_comercial
              AND cp.proveedor_id = v_proveedor
              AND cp.habilitado
        )) THEN
            RAISE EXCEPTION 'Producto no disponible';
        END IF;
    END IF;

    RETURN QUERY
    SELECT
        v.producto_id,
        v.referencia,
        v.nombre,
        v.slug,
        v.descripcion,
        m.nombre,
        t.nombre,
        ARRAY(
            SELECT c2.nombre
            FROM producto_categoria pc2
            JOIN categorias c2 ON c2.id = pc2.categoria_id AND c2.borrado = FALSE
            WHERE pc2.producto_id = v.producto_id AND pc2.borrado = FALSE
            ORDER BY c2.orden, c2.nombre
        )::text[],
        v.etiqueta_energetica,
        p.destacado,
        v.precio,
        COALESCE(d.precio_final, v.precio),
        COALESCE(d.descuento_pct, 0),
        COALESCE(d.descuento_origen, 'ninguno'),
        v.moneda,
        (SELECT r.url FROM recursos r WHERE r.id = v.imagen_principal_id),
        (SELECT r.url FROM recursos r WHERE r.id = v.imagen_plano_id),
        (
            SELECT COALESCE(jsonb_agg(j), '[]'::jsonb)
            FROM (
                SELECT jsonb_build_object(
                    'clave',  c.clave,
                    'nombre', c.nombre,
                    'unidad', c.unidad,
                    'grupo',  c.grupo,
                    'orden',  c.orden,
                    'valor',  CASE c.tipo_dato
                        WHEN 'texto'    THEN to_jsonb(pcv.valor_texto)
                        WHEN 'numero'   THEN to_jsonb(pcv.valor_numero)
                        WHEN 'booleano' THEN to_jsonb(pcv.valor_booleano)
                    END
                ) AS j
                FROM producto_caracteristica pcv
                JOIN caracteristicas c ON c.id = pcv.caracteristica_id
                WHERE pcv.producto_id = v.producto_id
                  AND pcv.borrado = FALSE AND c.borrado = FALSE
                ORDER BY c.grupo, c.orden, c.nombre
            ) x
        ),
        (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'url', r.url, 'alt', r.texto_alternativo,
                    'tipo', pr.tipo_en_producto, 'orden', pr.orden
                ) ORDER BY pr.orden
            ), '[]'::jsonb)
            FROM producto_recurso pr
            JOIN recursos r ON r.id = pr.recurso_id
            WHERE pr.producto_id = v.producto_id
              AND pr.borrado = FALSE AND r.borrado = FALSE
        ),
        p.proveedor_id,
        pr.nombre,
        p.datos,
        COALESCE((
            SELECT jsonb_build_object(
                    'camion',     to_jsonb(pt.camion),
                    'palet',      to_jsonb(pt.palet),
                    'franquicia', to_jsonb(pt.franquicia)
                )
                FROM v_precios_transporte pt
                WHERE pt.producto_id = v.producto_id
            ), '{}'::jsonb)
    FROM v_productos_precio_vigente v
    JOIN productos p ON p.id = v.producto_id
    LEFT JOIN marcas m ON m.id = p.marca_id
    LEFT JOIN tipos_producto t ON t.id = v.tipo_producto_id
    LEFT JOIN proveedores pr ON pr.id = p.proveedor_id AND pr.activo = TRUE AND pr.borrado = FALSE
    LEFT JOIN LATERAL fn_calcular_precio(v.producto_id, v_cliente) d ON TRUE
    WHERE v.producto_id = p_producto;
END;
$$;

GRANT EXECUTE ON FUNCTION fn_producto_detalle(UUID, UUID) TO anon, authenticated;

-- ---------------------------------------------------------------------------
-- 6. Catálogo (0007) + precios de transporte.
--    (DROP primero: CREATE OR REPLACE no permite cambiar el tipo de retorno.)
-- ---------------------------------------------------------------------------
DROP FUNCTION IF EXISTS fn_catalogo_usuario_v2(TEXT, TEXT, UUID, UUID, INTEGER, INTEGER, UUID);

CREATE OR REPLACE FUNCTION fn_catalogo_usuario_v2(
    p_busqueda     TEXT DEFAULT NULL,
    p_combustible  TEXT DEFAULT NULL,
    p_categoria    UUID DEFAULT NULL,
    p_marca        UUID DEFAULT NULL,
    p_limite       INT DEFAULT 100,
    p_offset       INT DEFAULT 0,
    p_cliente      UUID DEFAULT NULL
)
RETURNS TABLE (
    producto_id        UUID,
    referencia         VARCHAR,
    nombre             VARCHAR,
    slug               VARCHAR,
    descripcion        TEXT,
    marca              VARCHAR,
    tipo               VARCHAR,
    categorias         TEXT[],
    etiqueta_energetica VARCHAR,
    destacado          BOOLEAN,
    precio_base        NUMERIC,
    precio_final       NUMERIC,
    descuento_pct      NUMERIC,
    descuento_origen   VARCHAR,
    moneda             CHAR,
    imagen_url         TEXT,
    proveedor_id       UUID,
    proveedor_nombre   VARCHAR,
    precios_transporte JSONB
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_cliente   UUID;
    v_comercial UUID;
    v_todo      BOOLEAN := FALSE;
BEGIN
    -- Un comercial puede consultar el catálogo con las condiciones de un
    -- cliente asignado (para crear pedidos en su nombre).
    IF p_cliente IS NOT NULL
       AND NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente)) THEN
        RAISE EXCEPTION 'Sin permiso para consultar las condiciones de ese cliente';
    END IF;

    IF fn_es_comercial() OR fn_es_admin() THEN
        v_cliente := p_cliente; -- NULL => precios base
    ELSE
        v_cliente := auth.uid();
        IF v_cliente IS NOT NULL
           AND NOT EXISTS (SELECT 1 FROM usuarios WHERE id = v_cliente AND rol = 'cliente' AND borrado = FALSE) THEN
            v_cliente := NULL;
        END IF;
    END IF;

    -- Visibilidad por proveedor: anónimo y admin sin cliente objetivo ven
    -- todo (v_todo); cliente → su id_comercial; comercial → él mismo;
    -- admin con p_cliente → el id_comercial de ese cliente. Si el comercial
    -- efectivo es NULL, solo se ven productos sin proveedor asignado.
    IF auth.uid() IS NULL OR (fn_es_admin() AND v_cliente IS NULL) THEN
        v_todo := TRUE;
        v_comercial := NULL;
    ELSIF v_cliente IS NOT NULL THEN
        SELECT id_comercial INTO v_comercial FROM usuarios WHERE id = v_cliente;
    ELSIF fn_es_comercial() THEN
        v_comercial := auth.uid();
    ELSE
        v_comercial := NULL;
    END IF;

    IF p_limite IS NULL OR p_limite <= 0 OR p_limite > 2000 THEN p_limite := 2000; END IF;
    IF p_offset IS NULL OR p_offset < 0 THEN p_offset := 0; END IF;

    RETURN QUERY
    SELECT
        v.producto_id,
        v.referencia,
        v.nombre,
        v.slug,
        v.descripcion,
        m.nombre,
        t.nombre,
        ARRAY(
            SELECT c2.nombre
            FROM producto_categoria pc2
            JOIN categorias c2 ON c2.id = pc2.categoria_id AND c2.borrado = FALSE
            WHERE pc2.producto_id = v.producto_id AND pc2.borrado = FALSE
            ORDER BY c2.orden, c2.nombre
        )::text[],
        v.etiqueta_energetica,
        p.destacado,
        v.precio,
        COALESCE(d.precio_final, v.precio),
        COALESCE(d.descuento_pct, 0),
        COALESCE(d.descuento_origen, 'ninguno'),
        v.moneda,
        (SELECT r.url FROM recursos r WHERE r.id = v.imagen_principal_id),
        p.proveedor_id,
        pr.nombre,
        COALESCE((
            SELECT jsonb_build_object(
                    'camion',     to_jsonb(pt.camion),
                    'palet',      to_jsonb(pt.palet),
                    'franquicia', to_jsonb(pt.franquicia)
                )
                FROM v_precios_transporte pt
                WHERE pt.producto_id = v.producto_id
            ), '{}'::jsonb)
    FROM v_productos_precio_vigente v
    JOIN productos p ON p.id = v.producto_id
    LEFT JOIN marcas m ON m.id = p.marca_id
    LEFT JOIN tipos_producto t ON t.id = v.tipo_producto_id
    LEFT JOIN proveedores pr ON pr.id = p.proveedor_id AND pr.activo = TRUE AND pr.borrado = FALSE
    LEFT JOIN LATERAL fn_calcular_precio(v.producto_id, v_cliente) d ON TRUE
    WHERE v.precio IS NOT NULL
      AND (p_busqueda IS NULL
           OR v.nombre ILIKE '%' || p_busqueda || '%'
           OR v.referencia ILIKE '%' || p_busqueda || '%')
      AND (p_combustible IS NULL
           OR EXISTS (
               SELECT 1 FROM producto_categoria pc
               JOIN categorias c ON c.id = pc.categoria_id AND c.borrado = FALSE
               WHERE pc.producto_id = v.producto_id
                 AND pc.borrado = FALSE
                 AND c.combustible = p_combustible
           )
           OR NOT EXISTS (
               SELECT 1 FROM producto_categoria pc2
               JOIN categorias c2 ON c2.id = pc2.categoria_id AND c2.borrado = FALSE
               WHERE pc2.producto_id = v.producto_id
                 AND pc2.borrado = FALSE
                 AND c2.combustible IS NOT NULL
           ))
      AND (p_categoria IS NULL OR EXISTS (
            SELECT 1 FROM producto_categoria pc
            WHERE pc.producto_id = v.producto_id
              AND pc.categoria_id = p_categoria
              AND pc.borrado = FALSE
          ))
      AND (p_marca IS NULL OR p.marca_id = p_marca)
      AND (p.proveedor_id IS NULL
           OR (
               EXISTS (
                   SELECT 1 FROM proveedores prv
                   WHERE prv.id = p.proveedor_id
                     AND prv.activo = TRUE
                     AND prv.borrado = FALSE
               )
               AND (
                   v_todo
                   OR (v_comercial IS NOT NULL AND EXISTS (
                       SELECT 1 FROM comercial_proveedor cp
                       WHERE cp.comercial_id = v_comercial
                         AND cp.proveedor_id = p.proveedor_id
                         AND cp.habilitado
                   ))
               )
           ))
    ORDER BY p.destacado DESC, v.nombre ASC
    LIMIT p_limite OFFSET p_offset;
END;
$$;

GRANT EXECUTE ON FUNCTION fn_catalogo_usuario_v2(TEXT, TEXT, UUID, UUID, INTEGER, INTEGER, UUID)
TO anon, authenticated;


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0010_registro_cliente_seguro.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0010: El registro público SIEMPRE crea clientes (fix de seguridad)
--
-- CodeRabbit (revisión completa PR #4, alta): fn_handle_new_user (0002)
-- aceptaba el rol desde raw_user_meta_data, que controla el propio
-- registrante: cualquiera podía auto-provisionarse 'admin' o 'comercial'
-- en el registro público (escalada de privilegios local).
-- Aquí se recrea el trigger fijando SIEMPRE v_rol := 'cliente': los perfiles
-- admin/comercial solo se provisionan por seed o por flujo de administración,
-- nunca por registro público.
-- ============================================================================

CREATE OR REPLACE FUNCTION fn_handle_new_user()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_rol  rol_usuario;
    v_tipo tipo_cliente;
BEGIN
    -- El rol NO se toma de los metadatos del registrante (escalada de
    -- privilegios): el registro público siempre crea clientes.
    v_rol := 'cliente';

    v_tipo := NULLIF(NEW.raw_user_meta_data ->> 'tipo_cliente', '');
    IF v_rol = 'cliente' AND v_tipo IS NULL THEN
        v_tipo := 'particular';
    END IF;

    INSERT INTO usuarios (
        id, nombre, apellidos, email, telefono, rol, tipo_cliente,
        razon_social, nif_cif, pais_facturacion
    ) VALUES (
        NEW.id,
        COALESCE(NULLIF(NEW.raw_user_meta_data ->> 'nombre', ''), split_part(COALESCE(NEW.email, ''), '@', 1)),
        NULLIF(NEW.raw_user_meta_data ->> 'apellidos', ''),
        COALESCE(NEW.email, ''),
        NULLIF(NEW.raw_user_meta_data ->> 'telefono', ''),
        v_rol,
        v_tipo,
        NULLIF(NEW.raw_user_meta_data ->> 'razon_social', ''),
        NULLIF(NEW.raw_user_meta_data ->> 'nif_cif', ''),
        COALESCE(NULLIF(NEW.raw_user_meta_data ->> 'pais_facturacion', ''), 'ES')
    );
    RETURN NEW;
END;
$$;


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0011_seguridad_proveedores.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0011: Endurecimiento de seguridad de proveedores (CodeRabbit, Moderate)
--
-- 1) La tabla proveedores queda legible SOLO para admin: hoy cualquier
--    autenticado veía NIF/email/teléfono de todos los proveedores. Los
--    nombres llegan a comercial/cliente vía fn_proveedores_visibles y los
--    RPCs del catálogo (SECURITY DEFINER), no vía la tabla.
-- 2) fn_proveedores_visibles(): id+nombre según rol — admin: todos activos;
--    comercial: sus habilitados; cliente: los habilitados de su comercial;
--    anónimo: nada.
-- 3) editar_pedido: con p_lineas NULL solo se actualizan las observaciones
--    y se conservan las líneas (antes el DELETE las borraba).
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. Lectura de proveedores: solo admin.
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS pol_proveedores_select ON proveedores;
CREATE POLICY pol_proveedores_select ON proveedores
    FOR SELECT
    USING (fn_es_admin());

-- ---------------------------------------------------------------------------
-- 2. Proveedores visibles por rol (id + nombre, sin datos sensibles).
--    (Columnas cualificadas con alias: los OUT id/nombre de RETURNS TABLE
--    sombrearían las columnas de tabla en referencias sin cualificar.)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_proveedores_visibles()
RETURNS TABLE (id UUID, nombre VARCHAR)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid       UUID := auth.uid();
    v_rol       rol_usuario;
    v_comercial UUID;
BEGIN
    IF v_uid IS NULL THEN
        RETURN; -- anónimo: nada
    END IF;

    SELECT u.rol INTO v_rol
    FROM usuarios u
    WHERE u.id = v_uid AND u.borrado = FALSE AND u.activo = TRUE;

    IF v_rol IS NULL THEN
        RETURN; -- sin perfil activo: nada
    END IF;

    IF v_rol = 'admin' THEN
        RETURN QUERY
        SELECT p.id, p.nombre
        FROM proveedores p
        WHERE p.activo = TRUE AND p.borrado = FALSE
        ORDER BY p.nombre;
        RETURN;
    END IF;

    IF v_rol = 'comercial' THEN
        v_comercial := v_uid;
    ELSIF v_rol = 'cliente' THEN
        SELECT u.id_comercial INTO v_comercial FROM usuarios u WHERE u.id = v_uid;
    ELSE
        RETURN;
    END IF;

    IF v_comercial IS NULL THEN
        RETURN; -- cliente sin comercial asignado: nada
    END IF;

    RETURN QUERY
    SELECT p.id, p.nombre
    FROM proveedores p
    JOIN comercial_proveedor cp ON cp.proveedor_id = p.id
    WHERE cp.comercial_id = v_comercial
      AND cp.habilitado
      AND p.activo = TRUE
      AND p.borrado = FALSE
    ORDER BY p.nombre;
END;
$$;

GRANT EXECUTE ON FUNCTION fn_proveedores_visibles() TO authenticated;

-- ---------------------------------------------------------------------------
-- 3. editar_pedido: conserva las líneas cuando p_lineas es NULL.
--    Copia de la versión de 0007 (validación de proveedor único/habilitado y
--    congelación del proveedor) con dos ajustes: el DELETE+INSERT de líneas
--    pasa a estar dentro de IF p_lineas IS NOT NULL, y la congelación solo se
--    evalúa cuando llegan líneas nuevas (si no, un UPDATE de solo
--    observaciones en un pedido con proveedor congelado fallaría al comparar
--    v_proveedor NULL con el proveedor guardado).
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
    IF p_lineas IS NOT NULL THEN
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


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0012_bloqueo_productos_pedido.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0012: Bloqueo de productos al crear/editar pedido (CodeRabbit, Moderate)
--
-- Carrera detectada: si un admin reasigna el proveedor de un producto
-- MIENTRAS se crea/edita un pedido, las validaciones de proveedor único/
-- habilitado pueden observar conjuntos distintos (COUNT vs SELECT) y congelar
-- un proveedor incorrecto. Solución: bloquear las filas de los productos del
-- pedido al inicio de la operación (FOR SHARE) para serializar con la
-- reasignación administrativa (bloqueo corto, solo durante la transacción).
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. crear_pedido (0007) + bloqueo FOR SHARE de los productos de las líneas.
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
    -- transacción del pedido. Con p_lineas vacío o NULL el IN queda vacío y
    -- el bloqueo es un no-op.
    PERFORM 1
    FROM productos
    WHERE id IN (SELECT (l->>'producto_id')::uuid FROM jsonb_array_elements(p_lineas) l)
    FOR SHARE;

    -- Un solo proveedor por pedido (los productos sin proveedor no cuentan).
    IF p_lineas IS NOT NULL THEN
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

    -- El proveedor debe existir, estar activo y habilitado para el comercial
    -- del cliente; sin comercial asignado no se admiten líneas con proveedor.
    IF v_proveedor IS NOT NULL THEN
        IF NOT EXISTS (
            SELECT 1 FROM proveedores prv
            WHERE prv.id = v_proveedor AND prv.activo = TRUE AND prv.borrado = FALSE
        ) THEN
            RAISE EXCEPTION 'El proveedor no está disponible';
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
        v_uid,
        (SELECT id_comercial FROM usuarios WHERE id = v_cliente),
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
-- 2. editar_pedido (0011) + el MISMO bloqueo FOR SHARE cuando llegan líneas.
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
    IF p_lineas IS NOT NULL THEN
        -- Bloquea los productos de las líneas (FOR SHARE): serializa con la
        -- reasignación de proveedor del admin; bloqueo corto, solo durante
        -- la transacción del pedido.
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


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0013_catalogo_local.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0013: Catálogo local (offline) — snapshot + descuentos de cuenta + versión
--
-- Contrato congelado para la app:
--   * fn_catalogo_version()  → INTEGER (versión actual del catálogo).
--   * fn_catalogo_snapshot() → JSONB con categorías/marcas/proveedores/
--     productos publicados con precio vigente (datos técnicos + combustibles
--     + precios de transporte incluidos).
--   * fn_descuentos_cuenta() → JSONB con los descuentos efectivos de la
--     cuenta (general/producto/combustible/promo) y los proveedores
--     habilitados del comercial efectivo.
--   * catalogo_version + trigger fn_bump_catalogo_version sobre las tablas
--     del catálogo. NO se versionan descuentos ni asignaciones de proveedor:
--     viajan en fn_descuentos_cuenta (no forman parte del snapshot).
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. Versión del catálogo (una sola fila).
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS catalogo_version (
    id SMALLINT PRIMARY KEY DEFAULT 1 CHECK (id = 1),
    version INTEGER NOT NULL DEFAULT 1,
    actualizado_en TIMESTAMPTZ NOT NULL DEFAULT now()
);
INSERT INTO catalogo_version (id, version) VALUES (1, 1) ON CONFLICT (id) DO NOTHING;

CREATE OR REPLACE FUNCTION fn_catalogo_version()
RETURNS INTEGER
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    -- Clave de frescura diaria: los precios vigentes dependen de la fecha de
    -- negocio (fn_hoy/fecha_fin), así que la versión efectiva incluye los
    -- días desde epoch para invalidar cachés al cambiar de día.
    SELECT version + (SELECT (EXTRACT(EPOCH FROM now())::bigint / 86400)::int)
    FROM catalogo_version WHERE id = 1;
$$;

GRANT EXECUTE ON FUNCTION fn_catalogo_version() TO anon, authenticated;

-- ---------------------------------------------------------------------------
-- 2. Snapshot completo del catálogo local.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_catalogo_snapshot()
RETURNS JSONB
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
SELECT jsonb_build_object(
    'version', (SELECT version + (SELECT (EXTRACT(EPOCH FROM now())::bigint / 86400)::int)
                FROM catalogo_version WHERE id = 1),
    'categorias', (
        SELECT COALESCE(jsonb_agg(
            jsonb_build_object(
                'id',          c.id,
                'nombre',      c.nombre,
                'clave',       c.clave,
                'grupo',       c.grupo,
                'orden',       c.orden,
                'combustible', to_jsonb(c.combustible)
            )
            ORDER BY c.orden, c.nombre
        ), '[]'::jsonb)
        FROM categorias c
        WHERE c.activo = TRUE AND c.borrado = FALSE
    ),
    'marcas', (
        SELECT COALESCE(jsonb_agg(
            jsonb_build_object('id', m.id, 'nombre', m.nombre)
            ORDER BY m.nombre
        ), '[]'::jsonb)
        FROM marcas m
        WHERE m.activo = TRUE AND m.borrado = FALSE
    ),
    'proveedores', (
        SELECT COALESCE(jsonb_agg(
            jsonb_build_object('id', p.id, 'nombre', p.nombre)
            ORDER BY p.nombre
        ), '[]'::jsonb)
        FROM proveedores p
        WHERE p.activo = TRUE AND p.borrado = FALSE
    ),
    'productos', (
        SELECT COALESCE(jsonb_agg(prod_obj ORDER BY ord1 DESC, ord2), '[]'::jsonb)
        FROM (
            SELECT
                jsonb_build_object(
                    'producto_id',         v.producto_id,
                    'referencia',          v.referencia,
                    'nombre',              v.nombre,
                    'slug',                to_jsonb(v.slug),
                    'descripcion',         to_jsonb(v.descripcion),
                    'tipo',                to_jsonb(t.nombre),
                    'marca_id',            to_jsonb(p.marca_id),
                    'proveedor_id',        to_jsonb(p.proveedor_id),
                    'proveedor_nombre',    to_jsonb(pr.nombre),
                    'activo',              p.activo,
                    'destacado',           p.destacado,
                    'etiqueta_energetica', to_jsonb(v.etiqueta_energetica),
                    'imagen_url',          to_jsonb((SELECT r.url FROM recursos r WHERE r.id = v.imagen_principal_id)),
                    'plano_url',           to_jsonb((SELECT r.url FROM recursos r WHERE r.id = v.imagen_plano_id)),
                    'precio_base',         v.precio,
                    'precios_transporte',  COALESCE((
                        SELECT jsonb_build_object(
                            'camion',     to_jsonb(pt.camion),
                            'palet',      to_jsonb(pt.palet),
                            'franquicia', to_jsonb(pt.franquicia)
                        )
                        FROM v_precios_transporte pt
                        WHERE pt.producto_id = v.producto_id
                    ), '{}'::jsonb),
                    'combustibles', (
                        SELECT COALESCE(jsonb_agg(DISTINCT c.combustible), '[]'::jsonb)
                        FROM producto_categoria pc
                        JOIN categorias c ON c.id = pc.categoria_id AND c.borrado = FALSE
                        WHERE pc.producto_id = v.producto_id
                          AND pc.borrado = FALSE
                          AND c.combustible IS NOT NULL
                    ),
                    'categorias', (
                        SELECT COALESCE(jsonb_agg(pc.categoria_id ORDER BY c.orden, c.nombre), '[]'::jsonb)
                        FROM producto_categoria pc
                        JOIN categorias c ON c.id = pc.categoria_id AND c.borrado = FALSE
                        WHERE pc.producto_id = v.producto_id AND pc.borrado = FALSE
                    ),
                    'datos', p.datos,
                    'galeria', (
                        SELECT COALESCE(jsonb_agg(
                            jsonb_build_object(
                                'url', r.url, 'alt', r.texto_alternativo,
                                'tipo', pr.tipo_en_producto, 'orden', pr.orden
                            ) ORDER BY pr.orden
                        ), '[]'::jsonb)
                        FROM producto_recurso pr
                        JOIN recursos r ON r.id = pr.recurso_id
                        WHERE pr.producto_id = v.producto_id
                          AND pr.borrado = FALSE AND r.borrado = FALSE
                    )
                ) AS prod_obj,
                p.destacado AS ord1,
                v.nombre    AS ord2
            FROM v_productos_precio_vigente v
            JOIN productos p ON p.id = v.producto_id
            LEFT JOIN tipos_producto t ON t.id = v.tipo_producto_id
            LEFT JOIN proveedores pr ON pr.id = p.proveedor_id AND pr.activo = TRUE AND pr.borrado = FALSE
            WHERE p.activo = TRUE
              AND p.borrado = FALSE
              AND v.precio IS NOT NULL
              -- Coherencia con la visibilidad del catálogo (0007): un producto
              -- con proveedor inactivo o borrado NO se publica en el snapshot
              -- (el LEFT JOIN de arriba solo sirve para el nombre).
              AND (
                  p.proveedor_id IS NULL
                  OR EXISTS (
                      SELECT 1 FROM proveedores prv
                      WHERE prv.id = p.proveedor_id
                        AND prv.activo = TRUE
                        AND prv.borrado = FALSE
                  )
              )
        ) prods
    )
);
$$;

GRANT EXECUTE ON FUNCTION fn_catalogo_snapshot() TO anon, authenticated;

-- ---------------------------------------------------------------------------
-- 3. Descuentos de la cuenta + proveedores habilitados del comercial efectivo.
--    Permisos como fn_calcular_precio: cliente solo el propio; comercial solo
--    clientes asignados; admin todo.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_descuentos_cuenta(p_cliente UUID DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid        UUID := auth.uid();
    v_es_admin   BOOLEAN := fn_es_admin();
    v_cliente    UUID;
    v_general    NUMERIC;
    v_promo      NUMERIC := 0;
    v_comercial  UUID;
    v_proveedores JSONB := '[]'::jsonb;
BEGIN
    IF p_cliente IS NOT NULL
       AND NOT (v_es_admin OR p_cliente = v_uid OR fn_comercial_responsable(p_cliente)) THEN
        RAISE EXCEPTION 'Sin permiso para consultar las condiciones de ese cliente';
    END IF;

    -- Cliente efectivo: p_cliente para comercial/admin; el propio uid para un
    -- cliente; NULL para anónimo.
    IF v_es_admin OR fn_es_comercial() THEN
        v_cliente := p_cliente;
    ELSE
        v_cliente := v_uid;
    END IF;

    IF v_cliente IS NOT NULL THEN
        SELECT u.descuento_porcentaje INTO v_general FROM usuarios u WHERE u.id = v_cliente;

        SELECT COALESCE(MAX(descuento_porcentaje), 0) INTO v_promo
        FROM v_promociones_tienda_vigentes;
    END IF;

    -- Comercial efectivo para proveedores: cliente → su id_comercial;
    -- comercial → él mismo; admin sin p_cliente → todos los activos;
    -- anónimo → [].
    IF v_cliente IS NOT NULL THEN
        SELECT u.id_comercial INTO v_comercial FROM usuarios u WHERE u.id = v_cliente;
        IF v_comercial IS NOT NULL THEN
            SELECT COALESCE(jsonb_agg(cp.proveedor_id ORDER BY cp.proveedor_id), '[]'::jsonb)
            INTO v_proveedores
            FROM comercial_proveedor cp
            JOIN proveedores p ON p.id = cp.proveedor_id AND p.activo = TRUE AND p.borrado = FALSE
            WHERE cp.comercial_id = v_comercial AND cp.habilitado;
        END IF;
    ELSIF fn_es_comercial() THEN
        SELECT COALESCE(jsonb_agg(cp.proveedor_id ORDER BY cp.proveedor_id), '[]'::jsonb)
        INTO v_proveedores
        FROM comercial_proveedor cp
        JOIN proveedores p ON p.id = cp.proveedor_id AND p.activo = TRUE AND p.borrado = FALSE
        WHERE cp.comercial_id = v_uid AND cp.habilitado;
    ELSIF v_es_admin THEN
        SELECT COALESCE(jsonb_agg(p.id ORDER BY p.id), '[]'::jsonb)
        INTO v_proveedores
        FROM proveedores p
        WHERE p.activo = TRUE AND p.borrado = FALSE;
    END IF;

    RETURN jsonb_build_object(
        'cliente_id', to_jsonb(v_cliente),
        'general_pct', to_jsonb(v_general),
        'productos', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object('producto_id', d.producto_id, 'pct', d.descuento_porcentaje)
                ORDER BY d.producto_id
            ), '[]'::jsonb)
            FROM v_descuentos_cliente_producto_vigentes d
            WHERE d.cliente_id = v_cliente
        ),
        'combustibles', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object('combustible', d.combustible, 'pct', d.descuento_porcentaje)
                ORDER BY d.combustible
            ), '[]'::jsonb)
            FROM v_descuentos_cliente_combustible_vigentes d
            WHERE d.cliente_id = v_cliente
        ),
        'promo_pct', to_jsonb(v_promo),
        'proveedores_habilitados', v_proveedores
    );
END;
$$;

GRANT EXECUTE ON FUNCTION fn_descuentos_cuenta(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION fn_descuentos_cuenta(UUID) TO anon;

-- ---------------------------------------------------------------------------
-- 4. Bump de versión en cada cambio del catálogo (SECURITY DEFINER: el
--    UPDATE de catalogo_version lo ejecuta el owner aunque el DML lo haga
--    otro rol). Sin WHEN de columna: simple y robusto.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_bump_catalogo_version()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    UPDATE catalogo_version SET version = version + 1, actualizado_en = now() WHERE id = 1;
    RETURN COALESCE(NEW, OLD);
END;
$$;

DROP TRIGGER IF EXISTS trg_catalogo_version_productos ON productos;
CREATE TRIGGER trg_catalogo_version_productos
AFTER INSERT OR UPDATE OR DELETE ON productos
FOR EACH STATEMENT EXECUTE FUNCTION fn_bump_catalogo_version();

DROP TRIGGER IF EXISTS trg_catalogo_version_precios ON producto_precios;
CREATE TRIGGER trg_catalogo_version_precios
AFTER INSERT OR UPDATE OR DELETE ON producto_precios
FOR EACH STATEMENT EXECUTE FUNCTION fn_bump_catalogo_version();

DROP TRIGGER IF EXISTS trg_catalogo_version_precios_transporte ON producto_precios_transporte;
CREATE TRIGGER trg_catalogo_version_precios_transporte
AFTER INSERT OR UPDATE OR DELETE ON producto_precios_transporte
FOR EACH STATEMENT EXECUTE FUNCTION fn_bump_catalogo_version();

DROP TRIGGER IF EXISTS trg_catalogo_version_producto_categoria ON producto_categoria;
CREATE TRIGGER trg_catalogo_version_producto_categoria
AFTER INSERT OR UPDATE OR DELETE ON producto_categoria
FOR EACH STATEMENT EXECUTE FUNCTION fn_bump_catalogo_version();

DROP TRIGGER IF EXISTS trg_catalogo_version_categorias ON categorias;
CREATE TRIGGER trg_catalogo_version_categorias
AFTER INSERT OR UPDATE OR DELETE ON categorias
FOR EACH STATEMENT EXECUTE FUNCTION fn_bump_catalogo_version();

DROP TRIGGER IF EXISTS trg_catalogo_version_marcas ON marcas;
CREATE TRIGGER trg_catalogo_version_marcas
AFTER INSERT OR UPDATE OR DELETE ON marcas
FOR EACH STATEMENT EXECUTE FUNCTION fn_bump_catalogo_version();

DROP TRIGGER IF EXISTS trg_catalogo_version_tipos ON tipos_producto;
CREATE TRIGGER trg_catalogo_version_tipos
AFTER INSERT OR UPDATE OR DELETE ON tipos_producto
FOR EACH STATEMENT EXECUTE FUNCTION fn_bump_catalogo_version();

DROP TRIGGER IF EXISTS trg_catalogo_version_proveedores ON proveedores;
CREATE TRIGGER trg_catalogo_version_proveedores
AFTER INSERT OR UPDATE OR DELETE ON proveedores
FOR EACH STATEMENT EXECUTE FUNCTION fn_bump_catalogo_version();

-- Las URLs de imagen/plano del snapshot salen de recursos: también versiona.
DROP TRIGGER IF EXISTS trg_catalogo_version_recursos ON recursos;
CREATE TRIGGER trg_catalogo_version_recursos
AFTER INSERT OR UPDATE OR DELETE ON recursos
FOR EACH STATEMENT EXECUTE FUNCTION fn_bump_catalogo_version();


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0014_proveedores_admin.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0014: Consolidación de proveedores + creación de comerciales (admin)
--
-- El catálogo se reduce a DOS proveedores: Eider Biomasa (004) y Fansa
-- (005). Los tres proveedores antiguos del seed (Estufas Norte 001, Calor
-- Hogar 002, EcoCalor Global 003) se eliminan: sus productos y pedidos pasan
-- a Eider y sus asignaciones se desasignan. Además se añade el RPC
-- crear_comercial para provisionar comerciales desde el panel de admin.
-- (Idempotente: re-ejecutable en BD viva.)
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. Reasignar productos y pedidos de los proveedores antiguos a Eider.
-- ---------------------------------------------------------------------------
UPDATE productos
SET proveedor_id = '91000000-0000-4000-8000-000000000004'
WHERE proveedor_id IN (
    '91000000-0000-4000-8000-000000000001',
    '91000000-0000-4000-8000-000000000002',
    '91000000-0000-4000-8000-000000000003'
);

UPDATE pedidos
SET proveedor_id = '91000000-0000-4000-8000-000000000004'
WHERE proveedor_id IN (
    '91000000-0000-4000-8000-000000000001',
    '91000000-0000-4000-8000-000000000002',
    '91000000-0000-4000-8000-000000000003'
);

-- ---------------------------------------------------------------------------
-- 2. Desasignar los proveedores antiguos de los comerciales.
-- ---------------------------------------------------------------------------
DELETE FROM comercial_proveedor
WHERE proveedor_id IN (
    '91000000-0000-4000-8000-000000000001',
    '91000000-0000-4000-8000-000000000002',
    '91000000-0000-4000-8000-000000000003'
);

-- ---------------------------------------------------------------------------
-- 3. Eliminar los proveedores antiguos (guard: si quedan referencias en
--    productos/pedidos/comercial_proveedor, se aborta sin borrar).
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_refs BIGINT;
BEGIN
    SELECT COUNT(*) INTO v_refs
    FROM (
        SELECT 1 FROM productos
        WHERE proveedor_id IN (
            '91000000-0000-4000-8000-000000000001',
            '91000000-0000-4000-8000-000000000002',
            '91000000-0000-4000-8000-000000000003'
        )
        UNION ALL
        SELECT 1 FROM pedidos
        WHERE proveedor_id IN (
            '91000000-0000-4000-8000-000000000001',
            '91000000-0000-4000-8000-000000000002',
            '91000000-0000-4000-8000-000000000003'
        )
        UNION ALL
        SELECT 1 FROM comercial_proveedor
        WHERE proveedor_id IN (
            '91000000-0000-4000-8000-000000000001',
            '91000000-0000-4000-8000-000000000002',
            '91000000-0000-4000-8000-000000000003'
        )
    ) x;

    IF v_refs > 0 THEN
        RAISE EXCEPTION 'Quedan referencias a los proveedores antiguos; no se eliminan';
    END IF;

    DELETE FROM proveedores
    WHERE id IN (
        '91000000-0000-4000-8000-000000000001',
        '91000000-0000-4000-8000-000000000002',
        '91000000-0000-4000-8000-000000000003'
    );
END;
$$;

-- ---------------------------------------------------------------------------
-- 4. crear_comercial: provisiona un comercial desde el panel de admin.
--    El trigger de registro (0010) crea el perfil como cliente; este UPDATE
--    lo asciende a comercial (igual que el flujo de administración).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION crear_comercial(
    p_email     VARCHAR,
    p_password  VARCHAR,
    p_nombre    VARCHAR,
    p_apellidos VARCHAR DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    v_id UUID;
BEGIN
    IF NOT fn_es_admin() THEN
        RAISE EXCEPTION 'Solo un administrador puede crear comerciales';
    END IF;
    IF p_email IS NULL OR btrim(p_email) = '' THEN
        RAISE EXCEPTION 'El email es obligatorio';
    END IF;
    IF p_password IS NULL OR length(p_password) < 8 THEN
        RAISE EXCEPTION 'La contraseña debe tener al menos 8 caracteres';
    END IF;
    IF EXISTS (SELECT 1 FROM auth.users WHERE email = p_email) THEN
        RAISE EXCEPTION 'Ya existe un usuario con ese email';
    END IF;

    v_id := gen_random_uuid();

    INSERT INTO auth.users (
        instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
        created_at, updated_at, raw_app_meta_data, raw_user_meta_data,
        confirmation_token, recovery_token, email_change_token_new, email_change
    ) VALUES (
        '00000000-0000-0000-0000-000000000000',
        v_id,
        'authenticated',
        'authenticated',
        p_email,
        crypt(p_password, gen_salt('bf')),
        now(), now(), now(),
        '{"provider":"email","providers":["email"]}',
        jsonb_build_object('rol', 'comercial', 'nombre', p_nombre, 'apellidos', p_apellidos),
        '', '', '', ''
    );

    INSERT INTO auth.identities (id, user_id, identity_data, provider, provider_id, last_sign_in_at, created_at, updated_at)
    VALUES (
        gen_random_uuid(),
        v_id,
        jsonb_build_object('sub', v_id::text, 'email', p_email, 'email_verified', true),
        'email', p_email, now(), now(), now()
    );

    -- El trigger 0010 habrá creado el perfil como cliente; se asciende aquí.
    UPDATE usuarios
    SET rol = 'comercial',
        tipo_cliente = NULL,
        nombre = COALESCE(p_nombre, nombre),
        apellidos = COALESCE(p_apellidos, apellidos)
    WHERE id = v_id;

    INSERT INTO auditoria (tabla, registro_id, accion, realizado_por, datos_anteriores, datos_nuevos)
    VALUES ('usuarios', v_id, 'crear_comercial', auth.uid(), NULL,
            (SELECT to_jsonb(u) FROM usuarios u WHERE u.id = v_id));

    RETURN v_id;
END;
$$;

GRANT EXECUTE ON FUNCTION crear_comercial(VARCHAR, VARCHAR, VARCHAR, VARCHAR) TO authenticated;


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0016_catalogo_por_proveedor.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0016: Catálogo por proveedor — parámetro p_proveedor en fn_catalogo_usuario_v2
--
-- Añade un parámetro opcional p_proveedor AL FINAL (filtro por proveedor del
-- catálogo, usado por la vista de admin "catálogo por proveedor"). Copia de
-- la versión vigente de 0009 (columnas, visibilidad y filtros intactos) con
-- la única adición del filtro de proveedor.
-- ============================================================================

DROP FUNCTION IF EXISTS fn_catalogo_usuario_v2(TEXT, TEXT, UUID, UUID, INTEGER, INTEGER, UUID);

CREATE OR REPLACE FUNCTION fn_catalogo_usuario_v2(
    p_busqueda     TEXT DEFAULT NULL,
    p_combustible  TEXT DEFAULT NULL,
    p_categoria    UUID DEFAULT NULL,
    p_marca        UUID DEFAULT NULL,
    p_limite       INT DEFAULT 100,
    p_offset       INT DEFAULT 0,
    p_cliente      UUID DEFAULT NULL,
    p_proveedor    UUID DEFAULT NULL
)
RETURNS TABLE (
    producto_id        UUID,
    referencia         VARCHAR,
    nombre             VARCHAR,
    slug               VARCHAR,
    descripcion        TEXT,
    marca              VARCHAR,
    tipo               VARCHAR,
    categorias         TEXT[],
    etiqueta_energetica VARCHAR,
    destacado          BOOLEAN,
    precio_base        NUMERIC,
    precio_final       NUMERIC,
    descuento_pct      NUMERIC,
    descuento_origen   VARCHAR,
    moneda             CHAR,
    imagen_url         TEXT,
    proveedor_id       UUID,
    proveedor_nombre   VARCHAR,
    precios_transporte JSONB
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_cliente   UUID;
    v_comercial UUID;
    v_todo      BOOLEAN := FALSE;
BEGIN
    -- Un comercial puede consultar el catálogo con las condiciones de un
    -- cliente asignado (para crear pedidos en su nombre).
    IF p_cliente IS NOT NULL
       AND NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente)) THEN
        RAISE EXCEPTION 'Sin permiso para consultar las condiciones de ese cliente';
    END IF;

    IF fn_es_comercial() OR fn_es_admin() THEN
        v_cliente := p_cliente; -- NULL => precios base
    ELSE
        v_cliente := auth.uid();
        IF v_cliente IS NOT NULL
           AND NOT EXISTS (SELECT 1 FROM usuarios WHERE id = v_cliente AND rol = 'cliente' AND borrado = FALSE) THEN
            v_cliente := NULL;
        END IF;
    END IF;

    -- Visibilidad por proveedor: anónimo y admin sin cliente objetivo ven
    -- todo (v_todo); cliente → su id_comercial; comercial → él mismo;
    -- admin con p_cliente → el id_comercial de ese cliente. Si el comercial
    -- efectivo es NULL, solo se ven productos sin proveedor asignado.
    IF auth.uid() IS NULL OR (fn_es_admin() AND v_cliente IS NULL) THEN
        v_todo := TRUE;
        v_comercial := NULL;
    ELSIF v_cliente IS NOT NULL THEN
        SELECT id_comercial INTO v_comercial FROM usuarios WHERE id = v_cliente;
    ELSIF fn_es_comercial() THEN
        v_comercial := auth.uid();
    ELSE
        v_comercial := NULL;
    END IF;

    IF p_limite IS NULL OR p_limite <= 0 OR p_limite > 2000 THEN p_limite := 2000; END IF;
    IF p_offset IS NULL OR p_offset < 0 THEN p_offset := 0; END IF;

    RETURN QUERY
    SELECT
        v.producto_id,
        v.referencia,
        v.nombre,
        v.slug,
        v.descripcion,
        m.nombre,
        t.nombre,
        ARRAY(
            SELECT c2.nombre
            FROM producto_categoria pc2
            JOIN categorias c2 ON c2.id = pc2.categoria_id AND c2.borrado = FALSE
            WHERE pc2.producto_id = v.producto_id AND pc2.borrado = FALSE
            ORDER BY c2.orden, c2.nombre
        )::text[],
        v.etiqueta_energetica,
        p.destacado,
        v.precio,
        COALESCE(d.precio_final, v.precio),
        COALESCE(d.descuento_pct, 0),
        COALESCE(d.descuento_origen, 'ninguno'),
        v.moneda,
        (SELECT r.url FROM recursos r WHERE r.id = v.imagen_principal_id),
        p.proveedor_id,
        pr.nombre,
        COALESCE((
            SELECT jsonb_build_object(
                    'camion',     to_jsonb(pt.camion),
                    'palet',      to_jsonb(pt.palet),
                    'franquicia', to_jsonb(pt.franquicia)
                )
                FROM v_precios_transporte pt
                WHERE pt.producto_id = v.producto_id
            ), '{}'::jsonb)
    FROM v_productos_precio_vigente v
    JOIN productos p ON p.id = v.producto_id
    LEFT JOIN marcas m ON m.id = p.marca_id
    LEFT JOIN tipos_producto t ON t.id = v.tipo_producto_id
    LEFT JOIN proveedores pr ON pr.id = p.proveedor_id AND pr.activo = TRUE AND pr.borrado = FALSE
    LEFT JOIN LATERAL fn_calcular_precio(v.producto_id, v_cliente) d ON TRUE
    WHERE v.precio IS NOT NULL
      AND (p_busqueda IS NULL
           OR v.nombre ILIKE '%' || p_busqueda || '%'
           OR v.referencia ILIKE '%' || p_busqueda || '%')
      AND (p_combustible IS NULL
           OR EXISTS (
               SELECT 1 FROM producto_categoria pc
               JOIN categorias c ON c.id = pc.categoria_id AND c.borrado = FALSE
               WHERE pc.producto_id = v.producto_id
                 AND pc.borrado = FALSE
                 AND c.combustible = p_combustible
           )
           OR NOT EXISTS (
               SELECT 1 FROM producto_categoria pc2
               JOIN categorias c2 ON c2.id = pc2.categoria_id AND c2.borrado = FALSE
               WHERE pc2.producto_id = v.producto_id
                 AND pc2.borrado = FALSE
                 AND c2.combustible IS NOT NULL
           ))
      AND (p_categoria IS NULL OR EXISTS (
            SELECT 1 FROM producto_categoria pc
            WHERE pc.producto_id = v.producto_id
              AND pc.categoria_id = p_categoria
              AND pc.borrado = FALSE
          ))
      AND (p_marca IS NULL OR p.marca_id = p_marca)
      AND (p_proveedor IS NULL OR p.proveedor_id = p_proveedor)
      AND (p.proveedor_id IS NULL
           OR (
               EXISTS (
                   SELECT 1 FROM proveedores prv
                   WHERE prv.id = p.proveedor_id
                     AND prv.activo = TRUE
                     AND prv.borrado = FALSE
               )
               AND (
                   v_todo
                   OR (v_comercial IS NOT NULL AND EXISTS (
                       SELECT 1 FROM comercial_proveedor cp
                       WHERE cp.comercial_id = v_comercial
                         AND cp.proveedor_id = p.proveedor_id
                         AND cp.habilitado
                   ))
               )
           ))
    ORDER BY p.destacado DESC, v.nombre ASC
    LIMIT p_limite OFFSET p_offset;
END;
$$;

GRANT EXECUTE ON FUNCTION fn_catalogo_usuario_v2(TEXT, TEXT, UUID, UUID, INTEGER, INTEGER, UUID, UUID)
TO anon, authenticated;


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0017_proveedor_icono.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0017: Icono de proveedor
--
-- `proveedores.icono`: nombre del icono lucide que usa la UI para el
-- proveedor ('flame', 'flower', ...). NULL = sin icono.
-- ============================================================================

ALTER TABLE proveedores
    ADD COLUMN IF NOT EXISTS icono VARCHAR(20) DEFAULT NULL;

-- Idempotente: solo toca los dos proveedores vigentes.
UPDATE proveedores SET icono = 'flame'
WHERE id = '91000000-0000-4000-8000-000000000004'; -- Eider Biomasa

UPDATE proveedores SET icono = 'flower'
WHERE id = '91000000-0000-4000-8000-000000000005'; -- Fansa


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0018_proveedor_color.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0018: Color de proveedor
--
-- `proveedores.color`: color HEX (#RRGGBB) del proveedor para la UI (temas
-- de tarjeta, chips, etc.). NULL = sin color (la UI usa el primario global).
-- ============================================================================

ALTER TABLE proveedores
    ADD COLUMN IF NOT EXISTS color VARCHAR(7) DEFAULT NULL;

-- Idempotente: solo toca los dos proveedores vigentes.
UPDATE proveedores SET color = '#E1680F'
WHERE id = '91000000-0000-4000-8000-000000000004'; -- Eider Biomasa

UPDATE proveedores SET color = '#6FC2B9'
WHERE id = '91000000-0000-4000-8000-000000000005'; -- Fansa


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0019_proveedores_visibles_selector.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0019: fn_proveedores_visibles con icono/color y selector anónimo
--
-- Amplía fn_proveedores_visibles (0011) con las columnas icono y color
-- (0017/0018) y cambia el comportamiento anónimo: ahora devuelve TODOS los
-- proveedores activos y no borrados (el selector del catálogo anónimo los
-- necesita). El resto de reglas por rol se mantienen.
-- ============================================================================

DROP FUNCTION IF EXISTS fn_proveedores_visibles();

CREATE OR REPLACE FUNCTION fn_proveedores_visibles()
RETURNS TABLE (id UUID, nombre VARCHAR, icono VARCHAR, color VARCHAR)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid       UUID := auth.uid();
    v_rol       rol_usuario;
    v_comercial UUID;
BEGIN
    IF v_uid IS NULL THEN
        -- Anónimo: el selector del catálogo necesita la lista completa
        -- (sin datos sensibles: solo id/nombre/icono/color).
        RETURN QUERY
        SELECT p.id, p.nombre, p.icono, p.color
        FROM proveedores p
        WHERE p.activo = TRUE AND p.borrado = FALSE
        ORDER BY p.nombre;
        RETURN;
    END IF;

    SELECT u.rol INTO v_rol
    FROM usuarios u
    WHERE u.id = v_uid AND u.borrado = FALSE AND u.activo = TRUE;

    IF v_rol IS NULL THEN
        RETURN; -- sin perfil activo: nada
    END IF;

    IF v_rol = 'admin' THEN
        RETURN QUERY
        SELECT p.id, p.nombre, p.icono, p.color
        FROM proveedores p
        WHERE p.activo = TRUE AND p.borrado = FALSE
        ORDER BY p.nombre;
        RETURN;
    END IF;

    IF v_rol = 'comercial' THEN
        v_comercial := v_uid;
    ELSIF v_rol = 'cliente' THEN
        SELECT u.id_comercial INTO v_comercial FROM usuarios u WHERE u.id = v_uid;
    ELSE
        RETURN;
    END IF;

    IF v_comercial IS NULL THEN
        RETURN; -- cliente sin comercial asignado: nada
    END IF;

    RETURN QUERY
    SELECT p.id, p.nombre, p.icono, p.color
    FROM proveedores p
    JOIN comercial_proveedor cp ON cp.proveedor_id = p.id
    WHERE cp.comercial_id = v_comercial
      AND cp.habilitado
      AND p.activo = TRUE
      AND p.borrado = FALSE
    ORDER BY p.nombre;
END;
$$;

GRANT EXECUTE ON FUNCTION fn_proveedores_visibles() TO anon, authenticated;


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0020_catalogo_general.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0020: Catálogo General — comercial por defecto (ARQUITECTURA_ROLES §2)
--
-- * usuarios.es_catalogo_general: flag del comercial especial cuyo catálogo
--   ve el anónimo. Único (índice parcial) y solo para rol 'comercial'.
-- * El flag lo gestiona SOLO el backend (postgres/service_role): se amplía
--   el trigger de protección de campos para que ni el admin de UI ni el
--   propio comercial puedan cambiarlo.
-- * Marca el comercial de desarrollo (comercial@estufas.local) y le habilita
--   TODOS los proveedores activos (idempotente; en BD viva).
-- ============================================================================

ALTER TABLE usuarios
    ADD COLUMN IF NOT EXISTS es_catalogo_general BOOLEAN NOT NULL DEFAULT FALSE;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'chk_usuarios_catalogo_general'
    ) THEN
        ALTER TABLE usuarios ADD CONSTRAINT chk_usuarios_catalogo_general
            CHECK (es_catalogo_general = FALSE OR rol = 'comercial');
    END IF;
END;
$$;

CREATE UNIQUE INDEX IF NOT EXISTS uix_usuarios_catalogo_general
    ON usuarios (es_catalogo_general) WHERE es_catalogo_general = TRUE;

-- ---------------------------------------------------------------------------
-- Protección del flag: solo postgres/service_role. El resto de columnas
-- protegidas mantiene el comportamiento de 0002 (admin puede).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_usuarios_proteger_campos()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    -- El flag de catálogo general solo lo gestiona el backend (migración/seed).
    IF NEW.es_catalogo_general IS DISTINCT FROM OLD.es_catalogo_general
       AND current_user NOT IN ('postgres', 'service_role') THEN
        RAISE EXCEPTION 'El flag de catálogo general solo lo gestiona el backend';
    END IF;

    IF current_user IN ('postgres', 'service_role') OR fn_es_admin() THEN
        RETURN NEW;
    END IF;

    IF NEW.rol IS DISTINCT FROM OLD.rol
    OR NEW.id_comercial IS DISTINCT FROM OLD.id_comercial
    OR NEW.descuento_porcentaje IS DISTINCT FROM OLD.descuento_porcentaje
    OR NEW.activo IS DISTINCT FROM OLD.activo
    OR NEW.borrado IS DISTINCT FROM OLD.borrado
    OR NEW.deleted_at IS DISTINCT FROM OLD.deleted_at
    OR NEW.deleted_by IS DISTINCT FROM OLD.deleted_by THEN
        RAISE EXCEPTION 'Solo un administrador puede modificar rol, asignación comercial, descuentos o estado del usuario';
    END IF;
    RETURN NEW;
END;
$$;

-- ---------------------------------------------------------------------------
-- Marcar el comercial de desarrollo como catálogo general (solo si no hay
-- otro) y habilitarle todos los proveedores activos.
-- ---------------------------------------------------------------------------
UPDATE usuarios
SET es_catalogo_general = TRUE
WHERE email = 'comercial@estufas.local'
  AND rol = 'comercial'
  AND NOT EXISTS (SELECT 1 FROM usuarios WHERE es_catalogo_general = TRUE);

INSERT INTO comercial_proveedor (comercial_id, proveedor_id, habilitado, creado_por)
SELECT u.id, p.id, TRUE, NULL
FROM usuarios u
CROSS JOIN proveedores p
WHERE u.email = 'comercial@estufas.local'
  AND u.rol = 'comercial'
  AND p.activo = TRUE
  AND p.borrado = FALSE
ON CONFLICT (comercial_id, proveedor_id) DO UPDATE SET habilitado = TRUE;


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0021_comercial_defecto.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0021: Comercial por defecto — asignación automática (ARQUITECTURA_ROLES §2)
--
-- * fn_comercial_defecto(): id del comercial con es_catalogo_general = TRUE.
-- * fn_asignar_comercial_defecto(): para el usuario actual — si es cliente
--   sin comercial, se le asigna el defecto y se devuelve; si ya tiene
--   comercial, se devuelve el suyo; si no es cliente, NULL.
-- * Trigger AFTER INSERT en usuarios: las altas nuevas de clientes sin
--   comercial reciben el defecto automáticamente.
-- ============================================================================

CREATE OR REPLACE FUNCTION fn_comercial_defecto()
RETURNS UUID
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT u.id
    FROM usuarios u
    WHERE u.es_catalogo_general = TRUE
      AND u.rol = 'comercial'
      AND u.borrado = FALSE
    LIMIT 1;
$$;

GRANT EXECUTE ON FUNCTION fn_comercial_defecto() TO authenticated;

CREATE OR REPLACE FUNCTION fn_asignar_comercial_defecto()
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid       UUID := auth.uid();
    v_rol       rol_usuario;
    v_comercial UUID;
BEGIN
    IF v_uid IS NULL THEN
        RETURN NULL;
    END IF;

    SELECT u.rol, u.id_comercial INTO v_rol, v_comercial
    FROM usuarios u
    WHERE u.id = v_uid AND u.borrado = FALSE;

    IF v_rol IS DISTINCT FROM 'cliente' THEN
        RETURN NULL;
    END IF;

    IF v_comercial IS NOT NULL THEN
        RETURN v_comercial; -- ya tiene comercial: el suyo
    END IF;

    v_comercial := fn_comercial_defecto();
    IF v_comercial IS NOT NULL THEN
        UPDATE usuarios SET id_comercial = v_comercial
        WHERE id = v_uid AND id_comercial IS NULL;
    END IF;

    RETURN v_comercial;
END;
$$;

GRANT EXECUTE ON FUNCTION fn_asignar_comercial_defecto() TO authenticated;

-- Alta de clientes: asignación automática del comercial por defecto.
-- (SECURITY DEFINER: el UPDATE de id_comercial lo hace el owner y no choca
-- con el trigger de protección de campos.)
CREATE OR REPLACE FUNCTION fn_usuarios_asignar_comercial_defecto()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NEW.rol = 'cliente' AND NEW.id_comercial IS NULL THEN
        UPDATE usuarios
        SET id_comercial = fn_comercial_defecto()
        WHERE id = NEW.id AND id_comercial IS NULL;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_usuarios_asignar_comercial_defecto ON usuarios;
CREATE TRIGGER trg_usuarios_asignar_comercial_defecto
AFTER INSERT ON usuarios
FOR EACH ROW EXECUTE FUNCTION fn_usuarios_asignar_comercial_defecto();


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0022_proveedores_visibles_defecto.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0022: fn_proveedores_visibles — anónimo ve el catálogo general
--    (ARQUITECTURA_ROLES §2/§3.1)
--
-- Reescribe la función de 0019 (misma firma id/nombre/icono/color) con la
-- regla nueva: el ANÓNIMO ve los proveedores del comercial POR DEFECTO
-- (habilitados y activos), no todos. El cliente sin comercial también ve los
-- del defecto. El resto de ramas se mantiene.
-- ============================================================================

DROP FUNCTION IF EXISTS fn_proveedores_visibles();

CREATE OR REPLACE FUNCTION fn_proveedores_visibles()
RETURNS TABLE (id UUID, nombre VARCHAR, icono VARCHAR, color VARCHAR)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid       UUID := auth.uid();
    v_rol       rol_usuario;
    v_comercial UUID;
BEGIN
    IF v_uid IS NULL THEN
        -- Anónimo: el Catálogo General = proveedores del comercial por
        -- defecto (habilitados y activos).
        v_comercial := fn_comercial_defecto();
        IF v_comercial IS NULL THEN
            RETURN;
        END IF;
        RETURN QUERY
        SELECT p.id, p.nombre, p.icono, p.color
        FROM proveedores p
        JOIN comercial_proveedor cp ON cp.proveedor_id = p.id
        WHERE cp.comercial_id = v_comercial
          AND cp.habilitado
          AND p.activo = TRUE
          AND p.borrado = FALSE
        ORDER BY p.nombre;
        RETURN;
    END IF;

    SELECT u.rol INTO v_rol
    FROM usuarios u
    WHERE u.id = v_uid AND u.borrado = FALSE AND u.activo = TRUE;

    IF v_rol IS NULL THEN
        RETURN; -- sin perfil activo: nada
    END IF;

    IF v_rol = 'admin' THEN
        RETURN QUERY
        SELECT p.id, p.nombre, p.icono, p.color
        FROM proveedores p
        WHERE p.activo = TRUE AND p.borrado = FALSE
        ORDER BY p.nombre;
        RETURN;
    END IF;

    IF v_rol = 'comercial' THEN
        v_comercial := v_uid;
    ELSIF v_rol = 'cliente' THEN
        SELECT u.id_comercial INTO v_comercial FROM usuarios u WHERE u.id = v_uid;
        IF v_comercial IS NULL THEN
            v_comercial := fn_comercial_defecto(); -- cliente sin comercial: defecto
        END IF;
    ELSE
        RETURN;
    END IF;

    IF v_comercial IS NULL THEN
        RETURN;
    END IF;

    RETURN QUERY
    SELECT p.id, p.nombre, p.icono, p.color
    FROM proveedores p
    JOIN comercial_proveedor cp ON cp.proveedor_id = p.id
    WHERE cp.comercial_id = v_comercial
      AND cp.habilitado
      AND p.activo = TRUE
      AND p.borrado = FALSE
    ORDER BY p.nombre;
END;
$$;

GRANT EXECUTE ON FUNCTION fn_proveedores_visibles() TO anon, authenticated;


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0023_creador_pedidos.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0023: Actor real y comercial del cliente en pedidos (ARQUITECTURA_ROLES §3)
--
-- * crear_pedido: `creado_por` = auth.uid() SIEMPRE (actor real: cliente,
--   comercial o admin) y `comercial_id` = id_comercial del cliente con
--   fallback al comercial por defecto (fn_comercial_defecto). El resto de
--   validaciones (roles/alcance, proveedor único/habilitado, precios
--   congelados, FOR SHARE) se mantiene exactamente igual que en 0012.
-- * fn_pedido_detalle(p_pedido): RPC nuevo para que la app muestre QUIÉN
--   creó el pedido — devuelve todas las columnas de pedidos + creado_por
--   (ya incluido), creado_por_nombre y creado_por_rol, con el alcance:
--   cliente su pedido, comercial su cartera, admin todo.
--   (No existían RPCs de listado/detalle de pedidos: la app lee la tabla
--   con RLS; este RPC cubre la atribución de creador sin exponer datos.)
-- ============================================================================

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
    -- transacción del pedido. Con p_lineas vacío o NULL el IN queda vacío y
    -- el bloqueo es un no-op.
    PERFORM 1
    FROM productos
    WHERE id IN (SELECT (l->>'producto_id')::uuid FROM jsonb_array_elements(p_lineas) l)
    FOR SHARE;

    -- Un solo proveedor por pedido (los productos sin proveedor no cuentan).
    IF p_lineas IS NOT NULL THEN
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

    -- El proveedor debe existir, estar activo y habilitado para el comercial
    -- del cliente; sin comercial asignado no se admiten líneas con proveedor.
    IF v_proveedor IS NOT NULL THEN
        IF NOT EXISTS (
            SELECT 1 FROM proveedores prv
            WHERE prv.id = v_proveedor AND prv.activo = TRUE AND prv.borrado = FALSE
        ) THEN
            RAISE EXCEPTION 'El proveedor no está disponible';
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
-- Detalle de pedido con atribución del creador (para "Creado por: ...").
-- Alcance: cliente su pedido; comercial su cartera; admin todo.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_pedido_detalle(p_pedido UUID)
RETURNS TABLE (
    id                UUID,
    numero_pedido     BIGINT,
    cliente_id        UUID,
    creado_por        UUID,
    creado_por_nombre VARCHAR,
    creado_por_rol    rol_usuario,
    comercial_id      UUID,
    estado            estado_pedido,
    fecha_pedido      TIMESTAMPTZ,
    observaciones     TEXT,
    moneda            CHAR(3),
    proveedor_id      UUID,
    borrado           BOOLEAN,
    created_at        TIMESTAMPTZ,
    updated_at        TIMESTAMPTZ,
    deleted_at        TIMESTAMPTZ,
    deleted_by        UUID
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT pe.id,
           pe.numero_pedido,
           pe.cliente_id,
           pe.creado_por,
           u.nombre,
           u.rol,
           pe.comercial_id,
           pe.estado,
           pe.fecha_pedido,
           pe.observaciones,
           pe.moneda,
           pe.proveedor_id,
           pe.borrado,
           pe.created_at,
           pe.updated_at,
           pe.deleted_at,
           pe.deleted_by
    FROM pedidos pe
    LEFT JOIN usuarios u ON u.id = pe.creado_por
    WHERE pe.id = p_pedido
      AND pe.borrado = FALSE
      AND (fn_es_admin()
           OR pe.cliente_id = auth.uid()
           OR fn_comercial_responsable(pe.cliente_id));
$$;

GRANT EXECUTE ON FUNCTION fn_pedido_detalle(UUID) TO authenticated;


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0024_descuentos_proveedor_tablas.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0024: Descuentos por proveedor y por categoría + historial de descuentos
--
-- Decisiones cerradas: (1) gana el MÁS PRECISO (producto > categoría >
-- proveedor > general, aunque el % sea menor); (2) "categoría" = tabla
-- categorias + producto_categoria, ACOTADA al proveedor del producto;
-- (3) no se acumulan (0% específico sustituye); (4) el admin puede escribir
-- descuentos de clientes de comerciales y TODO cambio queda en
-- descuentos_historial con el actor real y su rol.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. Tablas de descuentos por proveedor y por categoría (un solo descuento
--    activo por cliente+nivel; borrado lógico para el historial).
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS descuentos_cliente_proveedor (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    cliente_id UUID NOT NULL REFERENCES usuarios(id) ON DELETE RESTRICT,
    proveedor_id UUID NOT NULL REFERENCES proveedores(id) ON DELETE RESTRICT,
    descuento_porcentaje NUMERIC(5,2) NOT NULL
        CHECK (descuento_porcentaje >= 0 AND descuento_porcentaje <= 100),
    creado_por UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    creado_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    actualizado_por UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    actualizado_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    deleted_at TIMESTAMPTZ
);
CREATE UNIQUE INDEX IF NOT EXISTS uq_descuentos_cliente_proveedor_activo
    ON descuentos_cliente_proveedor (cliente_id, proveedor_id) WHERE borrado = FALSE;

CREATE TABLE IF NOT EXISTS descuentos_cliente_categoria (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    cliente_id UUID NOT NULL REFERENCES usuarios(id) ON DELETE RESTRICT,
    proveedor_id UUID NOT NULL REFERENCES proveedores(id) ON DELETE RESTRICT,
    categoria_id UUID NOT NULL REFERENCES categorias(id) ON DELETE RESTRICT,
    descuento_porcentaje NUMERIC(5,2) NOT NULL
        CHECK (descuento_porcentaje >= 0 AND descuento_porcentaje <= 100),
    creado_por UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    creado_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    actualizado_por UUID REFERENCES usuarios(id) ON DELETE RESTRICT,
    actualizado_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    borrado BOOLEAN NOT NULL DEFAULT FALSE,
    deleted_at TIMESTAMPTZ
);
CREATE UNIQUE INDEX IF NOT EXISTS uq_descuentos_cliente_categoria_activo
    ON descuentos_cliente_categoria (cliente_id, proveedor_id, categoria_id) WHERE borrado = FALSE;

-- ---------------------------------------------------------------------------
-- 2. Historial de descuentos (las 4 fuentes: general, proveedor, categoría,
--    producto). Solo inserciones: las escriben los triggers (SECURITY
--    DEFINER); nadie edita ni borra entradas.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS descuentos_historial (
    id BIGSERIAL PRIMARY KEY,
    cliente_id UUID NOT NULL REFERENCES usuarios(id) ON DELETE RESTRICT,
    proveedor_id UUID REFERENCES proveedores(id) ON DELETE SET NULL,
    categoria_id UUID REFERENCES categorias(id) ON DELETE SET NULL,
    producto_id UUID REFERENCES productos(id) ON DELETE SET NULL,
    nivel TEXT NOT NULL CHECK (nivel IN ('general', 'proveedor', 'categoria', 'producto')),
    descuento_porcentaje NUMERIC(5,2),
    accion TEXT NOT NULL CHECK (accion IN ('crear', 'actualizar', 'anular')),
    actor_id UUID REFERENCES usuarios(id) ON DELETE SET NULL,
    actor_rol rol_usuario,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS ix_descuentos_historial_cliente
    ON descuentos_historial (cliente_id, created_at DESC);
CREATE INDEX IF NOT EXISTS ix_descuentos_historial_fecha
    ON descuentos_historial (created_at DESC);

-- ---------------------------------------------------------------------------
-- 3. Triggers de historial (SECURITY DEFINER: escriben aunque el actor no
--    tenga permiso de INSERT sobre el historial; el actor real es
--    fn_app_user_id() = auth.uid() del llamante del RPC).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_historial_descuento_proveedor()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_accion TEXT;
    v_actor  UUID := fn_app_user_id();
    v_pct    NUMERIC(5,2);
BEGIN
    IF TG_OP = 'DELETE' THEN
        v_accion := 'anular';
        v_pct := OLD.descuento_porcentaje;
    ELSIF TG_OP = 'INSERT' THEN
        v_accion := 'crear';
        v_pct := NEW.descuento_porcentaje;
    ELSE
        v_accion := CASE WHEN NEW.borrado = TRUE AND OLD.borrado = FALSE THEN 'anular' ELSE 'actualizar' END;
        v_pct := NEW.descuento_porcentaje;
    END IF;

    INSERT INTO descuentos_historial (cliente_id, proveedor_id, nivel, descuento_porcentaje, accion, actor_id, actor_rol)
    VALUES (
        COALESCE(NEW.cliente_id, OLD.cliente_id),
        COALESCE(NEW.proveedor_id, OLD.proveedor_id),
        'proveedor',
        v_pct,
        v_accion,
        v_actor,
        (SELECT u.rol FROM usuarios u WHERE u.id = v_actor)
    );
    RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_historial_descuento_proveedor ON descuentos_cliente_proveedor;
CREATE TRIGGER trg_historial_descuento_proveedor
AFTER INSERT OR UPDATE OF descuento_porcentaje, borrado OR DELETE ON descuentos_cliente_proveedor
FOR EACH ROW EXECUTE FUNCTION fn_historial_descuento_proveedor();

CREATE OR REPLACE FUNCTION fn_historial_descuento_categoria()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_accion TEXT;
    v_actor  UUID := fn_app_user_id();
    v_pct    NUMERIC(5,2);
BEGIN
    IF TG_OP = 'DELETE' THEN
        v_accion := 'anular';
        v_pct := OLD.descuento_porcentaje;
    ELSIF TG_OP = 'INSERT' THEN
        v_accion := 'crear';
        v_pct := NEW.descuento_porcentaje;
    ELSE
        v_accion := CASE WHEN NEW.borrado = TRUE AND OLD.borrado = FALSE THEN 'anular' ELSE 'actualizar' END;
        v_pct := NEW.descuento_porcentaje;
    END IF;

    INSERT INTO descuentos_historial (cliente_id, proveedor_id, categoria_id, nivel, descuento_porcentaje, accion, actor_id, actor_rol)
    VALUES (
        COALESCE(NEW.cliente_id, OLD.cliente_id),
        COALESCE(NEW.proveedor_id, OLD.proveedor_id),
        COALESCE(NEW.categoria_id, OLD.categoria_id),
        'categoria',
        v_pct,
        v_accion,
        v_actor,
        (SELECT u.rol FROM usuarios u WHERE u.id = v_actor)
    );
    RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_historial_descuento_categoria ON descuentos_cliente_categoria;
CREATE TRIGGER trg_historial_descuento_categoria
AFTER INSERT OR UPDATE OF descuento_porcentaje, borrado OR DELETE ON descuentos_cliente_categoria
FOR EACH ROW EXECUTE FUNCTION fn_historial_descuento_categoria();

CREATE OR REPLACE FUNCTION fn_historial_descuento_producto()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_accion TEXT;
    v_actor  UUID := fn_app_user_id();
    v_pct    NUMERIC(5,2);
BEGIN
    IF TG_OP = 'DELETE' THEN
        v_accion := 'anular';
        v_pct := OLD.descuento_porcentaje;
    ELSIF TG_OP = 'INSERT' THEN
        v_accion := 'crear';
        v_pct := NEW.descuento_porcentaje;
    ELSE
        v_accion := CASE WHEN NEW.borrado = TRUE AND OLD.borrado = FALSE THEN 'anular' ELSE 'actualizar' END;
        v_pct := NEW.descuento_porcentaje;
    END IF;

    INSERT INTO descuentos_historial (cliente_id, producto_id, nivel, descuento_porcentaje, accion, actor_id, actor_rol)
    VALUES (
        COALESCE(NEW.cliente_id, OLD.cliente_id),
        COALESCE(NEW.producto_id, OLD.producto_id),
        'producto',
        v_pct,
        v_accion,
        v_actor,
        (SELECT u.rol FROM usuarios u WHERE u.id = v_actor)
    );
    RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_historial_descuento_producto ON descuentos_cliente_producto;
CREATE TRIGGER trg_historial_descuento_producto
AFTER INSERT OR UPDATE OF descuento_porcentaje, borrado OR DELETE ON descuentos_cliente_producto
FOR EACH ROW EXECUTE FUNCTION fn_historial_descuento_producto();

-- General: cambios en usuarios.descuento_porcentaje (solo clientes).
CREATE OR REPLACE FUNCTION fn_historial_descuento_general()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_accion TEXT;
    v_actor  UUID := fn_app_user_id();
BEGIN
    IF NEW.rol <> 'cliente' THEN
        RETURN NEW;
    END IF;

    v_accion := CASE
        WHEN OLD.descuento_porcentaje = 0 AND NEW.descuento_porcentaje > 0 THEN 'crear'
        WHEN NEW.descuento_porcentaje = 0 AND OLD.descuento_porcentaje > 0 THEN 'anular'
        ELSE 'actualizar'
    END;

    INSERT INTO descuentos_historial (cliente_id, nivel, descuento_porcentaje, accion, actor_id, actor_rol)
    VALUES (
        NEW.id,
        'general',
        NEW.descuento_porcentaje,
        v_accion,
        v_actor,
        (SELECT u.rol FROM usuarios u WHERE u.id = v_actor)
    );
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_historial_descuento_general ON usuarios;
CREATE TRIGGER trg_historial_descuento_general
AFTER UPDATE OF descuento_porcentaje ON usuarios
FOR EACH ROW EXECUTE FUNCTION fn_historial_descuento_general();

-- ---------------------------------------------------------------------------
-- 4. RLS (mismo patrón que descuentos_cliente_producto en 0002): el cliente
--    lee lo suyo; el comercial lee/escribe los de su cartera; el admin todo.
-- ---------------------------------------------------------------------------
ALTER TABLE descuentos_cliente_proveedor ENABLE ROW LEVEL SECURITY;

CREATE POLICY pol_descuentos_proveedor_select ON descuentos_cliente_proveedor
    FOR SELECT
    USING (
        borrado = FALSE
        AND (
            fn_es_admin()
            OR cliente_id = auth.uid()
            OR (fn_es_comercial() AND fn_comercial_responsable(cliente_id))
        )
    );

CREATE POLICY pol_descuentos_proveedor_insert ON descuentos_cliente_proveedor
    FOR INSERT
    WITH CHECK (fn_es_admin() OR (fn_es_comercial() AND fn_comercial_responsable(cliente_id)));

CREATE POLICY pol_descuentos_proveedor_update ON descuentos_cliente_proveedor
    FOR UPDATE
    USING (fn_es_admin() OR (fn_es_comercial() AND fn_comercial_responsable(cliente_id)))
    WITH CHECK (fn_es_admin() OR (fn_es_comercial() AND fn_comercial_responsable(cliente_id)));

CREATE POLICY pol_descuentos_proveedor_delete ON descuentos_cliente_proveedor
    FOR DELETE
    USING (fn_es_admin() OR (fn_es_comercial() AND fn_comercial_responsable(cliente_id)));

ALTER TABLE descuentos_cliente_categoria ENABLE ROW LEVEL SECURITY;

CREATE POLICY pol_descuentos_categoria_select ON descuentos_cliente_categoria
    FOR SELECT
    USING (
        borrado = FALSE
        AND (
            fn_es_admin()
            OR cliente_id = auth.uid()
            OR (fn_es_comercial() AND fn_comercial_responsable(cliente_id))
        )
    );

CREATE POLICY pol_descuentos_categoria_insert ON descuentos_cliente_categoria
    FOR INSERT
    WITH CHECK (fn_es_admin() OR (fn_es_comercial() AND fn_comercial_responsable(cliente_id)));

CREATE POLICY pol_descuentos_categoria_update ON descuentos_cliente_categoria
    FOR UPDATE
    USING (fn_es_admin() OR (fn_es_comercial() AND fn_comercial_responsable(cliente_id)))
    WITH CHECK (fn_es_admin() OR (fn_es_comercial() AND fn_comercial_responsable(cliente_id)));

CREATE POLICY pol_descuentos_categoria_delete ON descuentos_cliente_categoria
    FOR DELETE
    USING (fn_es_admin() OR (fn_es_comercial() AND fn_comercial_responsable(cliente_id)));

-- Historial: solo lectura (las escrituras las hacen los triggers SECURITY
-- DEFINER). Mismo alcance: cliente lo suyo, comercial su cartera, admin todo.
ALTER TABLE descuentos_historial ENABLE ROW LEVEL SECURITY;

CREATE POLICY pol_historial_select ON descuentos_historial
    FOR SELECT
    USING (
        fn_es_admin()
        OR cliente_id = auth.uid()
        OR (fn_es_comercial() AND fn_comercial_responsable(cliente_id))
    );

REVOKE INSERT, UPDATE, DELETE ON descuentos_historial FROM anon, authenticated;


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0025_descuentos_precedencia.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0025: Precedencia de descuentos — producto > categoría > proveedor > general
--
-- Decisiones cerradas: gana el MÁS PRECISO aunque el % sea menor; "categoría"
-- está acotada al proveedor del producto; no se acumulan (0% específico
-- sustituye); las promos de tienda se mantienen como ÚLTIMO RECURSO con el
-- comportamiento actual (ganan solo si su % es MAYOR que el descuento
-- elegido). El nivel "combustible" (0006) queda FUERA de la cadena: la tabla
-- se conserva por compatibilidad de datos, pero ya no se consulta.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. pedido_lineas.descuento_origen admite los orígenes nuevos.
-- ---------------------------------------------------------------------------
ALTER TABLE pedido_lineas
    DROP CONSTRAINT IF EXISTS chk_pedido_lineas_descuento_origen;
ALTER TABLE pedido_lineas
    DROP CONSTRAINT IF EXISTS pedido_lineas_descuento_origen_check;

ALTER TABLE pedido_lineas
    ADD CONSTRAINT chk_pedido_lineas_descuento_origen
        CHECK (descuento_origen IN (
            'ninguno',
            'cliente_general',
            'cliente_producto',
            'cliente_combustible',
            'cliente_categoria',
            'cliente_proveedor',
            'promocion_tienda',
            'ajuste_comercial'
        ));

-- ---------------------------------------------------------------------------
-- 2. fn_calcular_precio: producto > categoría > proveedor > general > promo.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_calcular_precio(p_producto UUID, p_cliente UUID DEFAULT NULL)
RETURNS TABLE (
    precio_base NUMERIC,
    descuento_pct NUMERIC,
    descuento_origen VARCHAR,
    precio_final NUMERIC
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_base   NUMERIC(12,2);
    v_gen    NUMERIC(5,2) := 0;
    v_esp    NUMERIC(5,2);
    v_cat    NUMERIC(5,2);
    v_prov   NUMERIC(5,2);
    v_promo  NUMERIC(5,2) := 0;
    v_disc   NUMERIC(5,2) := 0;
    v_origen VARCHAR(30) := 'ninguno';
    v_uid    UUID := auth.uid();
    v_proveedor_producto UUID;
BEGIN
    IF p_cliente IS NOT NULL THEN
        IF NOT (fn_es_admin() OR p_cliente = v_uid OR fn_comercial_responsable(p_cliente)) THEN
            RAISE EXCEPTION 'Sin permiso para consultar las condiciones de ese cliente';
        END IF;
        IF NOT EXISTS (
            SELECT 1 FROM usuarios WHERE id = p_cliente AND rol = 'cliente' AND borrado = FALSE
        ) THEN
            RAISE EXCEPTION 'El cliente % no existe o no está activo', p_cliente;
        END IF;
    END IF;

    SELECT precio INTO v_base
    FROM v_productos_precio_vigente
    WHERE producto_id = p_producto;

    IF v_base IS NULL THEN
        RAISE EXCEPTION 'El producto % no está publicado o no tiene precio vigente', p_producto;
    END IF;

    IF p_cliente IS NOT NULL THEN
        SELECT descuento_porcentaje INTO v_gen
        FROM usuarios WHERE id = p_cliente;

        SELECT descuento_porcentaje INTO v_esp
        FROM v_descuentos_cliente_producto_vigentes
        WHERE cliente_id = p_cliente AND producto_id = p_producto;

        -- Categoría y proveedor: acotados al proveedor del producto.
        SELECT pr.proveedor_id INTO v_proveedor_producto
        FROM productos pr
        WHERE pr.id = p_producto;

        IF v_proveedor_producto IS NOT NULL THEN
            SELECT d.descuento_porcentaje INTO v_prov
            FROM descuentos_cliente_proveedor d
            WHERE d.cliente_id = p_cliente
              AND d.proveedor_id = v_proveedor_producto
              AND d.borrado = FALSE;

            SELECT MAX(d.descuento_porcentaje) INTO v_cat
            FROM descuentos_cliente_categoria d
            WHERE d.cliente_id = p_cliente
              AND d.proveedor_id = v_proveedor_producto
              AND d.borrado = FALSE
              AND d.categoria_id IN (
                  SELECT pc.categoria_id
                  FROM producto_categoria pc
                  WHERE pc.producto_id = p_producto AND pc.borrado = FALSE
              );
        END IF;

        SELECT COALESCE(MAX(descuento_porcentaje), 0) INTO v_promo
        FROM v_promociones_tienda_vigentes;

        -- Precedencia por PRECISIÓN (el % no importa para elegir nivel).
        IF v_esp IS NOT NULL THEN
            v_disc := v_esp;
            v_origen := 'cliente_producto';
        ELSIF v_cat IS NOT NULL THEN
            v_disc := v_cat;
            v_origen := 'cliente_categoria';
        ELSIF v_prov IS NOT NULL THEN
            v_disc := v_prov;
            v_origen := 'cliente_proveedor';
        ELSIF v_gen > 0 THEN
            v_disc := v_gen;
            v_origen := 'cliente_general';
        END IF;

        -- Último recurso: la promo de tienda gana SOLO si su % es mayor.
        IF v_promo > v_disc THEN
            v_disc := v_promo;
            v_origen := 'promocion_tienda';
        END IF;
    END IF;

    precio_base := v_base;
    descuento_pct := v_disc;
    descuento_origen := v_origen;
    precio_final := round(v_base * (1 - v_disc / 100.0), 2);
    RETURN NEXT;
END;
$$;

-- ---------------------------------------------------------------------------
-- 3. fn_descuentos_cuenta: misma firma/columnas + listas de categorías y
--    proveedores (las de combustible se conservan por compatibilidad).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_descuentos_cuenta(p_cliente UUID DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid        UUID := auth.uid();
    v_es_admin   BOOLEAN := fn_es_admin();
    v_cliente    UUID;
    v_general    NUMERIC;
    v_promo      NUMERIC := 0;
    v_comercial  UUID;
    v_proveedores JSONB := '[]'::jsonb;
BEGIN
    IF p_cliente IS NOT NULL
       AND NOT (v_es_admin OR p_cliente = v_uid OR fn_comercial_responsable(p_cliente)) THEN
        RAISE EXCEPTION 'Sin permiso para consultar las condiciones de ese cliente';
    END IF;

    -- Cliente efectivo: p_cliente para comercial/admin; el propio uid para un
    -- cliente; NULL para anónimo.
    IF v_es_admin OR fn_es_comercial() THEN
        v_cliente := p_cliente;
    ELSE
        v_cliente := v_uid;
    END IF;

    IF v_cliente IS NOT NULL THEN
        SELECT u.descuento_porcentaje INTO v_general FROM usuarios u WHERE u.id = v_cliente;

        SELECT COALESCE(MAX(descuento_porcentaje), 0) INTO v_promo
        FROM v_promociones_tienda_vigentes;
    END IF;

    -- Comercial efectivo para proveedores: cliente → su id_comercial;
    -- comercial → él mismo; admin sin p_cliente → todos los activos;
    -- anónimo → [].
    IF v_cliente IS NOT NULL THEN
        SELECT u.id_comercial INTO v_comercial FROM usuarios u WHERE u.id = v_cliente;
        IF v_comercial IS NOT NULL THEN
            SELECT COALESCE(jsonb_agg(cp.proveedor_id ORDER BY cp.proveedor_id), '[]'::jsonb)
            INTO v_proveedores
            FROM comercial_proveedor cp
            JOIN proveedores p ON p.id = cp.proveedor_id AND p.activo = TRUE AND p.borrado = FALSE
            WHERE cp.comercial_id = v_comercial AND cp.habilitado;
        END IF;
    ELSIF fn_es_comercial() THEN
        SELECT COALESCE(jsonb_agg(cp.proveedor_id ORDER BY cp.proveedor_id), '[]'::jsonb)
        INTO v_proveedores
        FROM comercial_proveedor cp
        JOIN proveedores p ON p.id = cp.proveedor_id AND p.activo = TRUE AND p.borrado = FALSE
        WHERE cp.comercial_id = v_uid AND cp.habilitado;
    ELSIF v_es_admin THEN
        SELECT COALESCE(jsonb_agg(p.id ORDER BY p.id), '[]'::jsonb)
        INTO v_proveedores
        FROM proveedores p
        WHERE p.activo = TRUE AND p.borrado = FALSE;
    END IF;

    RETURN jsonb_build_object(
        'cliente_id', to_jsonb(v_cliente),
        'general_pct', to_jsonb(v_general),
        'productos', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object('producto_id', d.producto_id, 'pct', d.descuento_porcentaje)
                ORDER BY d.producto_id
            ), '[]'::jsonb)
            FROM v_descuentos_cliente_producto_vigentes d
            WHERE d.cliente_id = v_cliente
        ),
        'combustibles', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object('combustible', d.combustible, 'pct', d.descuento_porcentaje)
                ORDER BY d.combustible
            ), '[]'::jsonb)
            FROM v_descuentos_cliente_combustible_vigentes d
            WHERE d.cliente_id = v_cliente
        ),
        'categorias', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'proveedor_id', d.proveedor_id,
                    'categoria_id', d.categoria_id,
                    'pct', d.descuento_porcentaje
                )
                ORDER BY d.proveedor_id, d.categoria_id
            ), '[]'::jsonb)
            FROM descuentos_cliente_categoria d
            WHERE d.cliente_id = v_cliente AND d.borrado = FALSE
        ),
        'proveedores', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object('proveedor_id', d.proveedor_id, 'pct', d.descuento_porcentaje)
                ORDER BY d.proveedor_id
            ), '[]'::jsonb)
            FROM descuentos_cliente_proveedor d
            WHERE d.cliente_id = v_cliente AND d.borrado = FALSE
        ),
        'promo_pct', to_jsonb(v_promo),
        'proveedores_habilitados', v_proveedores
    );
END;
$$;

GRANT EXECUTE ON FUNCTION fn_descuentos_cuenta(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION fn_descuentos_cuenta(UUID) TO anon;


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0026_descuentos_rpc.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0026: RPCs de escritura de descuentos con auditoría (alcance admin/comercial)
--
-- Alcance: cliente → PROHIBIDO; comercial → solo su cartera; admin →
-- cualquier cliente. Cada cambio queda en descuentos_historial (triggers de
-- 0024) con el actor real (fn_app_user_id()) y su rol; los RPC de producto
-- existentes (asignar/anular_descuento_cliente_producto) ya validan alcance y
-- ahora también registran historial vía trigger.
-- ============================================================================

CREATE OR REPLACE FUNCTION fn_upsert_descuento_general(p_cliente UUID, p_porcentaje NUMERIC)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente)) THEN
        RAISE EXCEPTION 'Sin permiso para modificar descuentos de este cliente';
    END IF;
    IF p_porcentaje IS NULL OR p_porcentaje < 0 OR p_porcentaje > 100 THEN
        RAISE EXCEPTION 'Descuento fuera de rango';
    END IF;

    UPDATE usuarios SET descuento_porcentaje = round(p_porcentaje, 2) WHERE id = p_cliente;
END;
$$;

CREATE OR REPLACE FUNCTION fn_upsert_descuento_proveedor(
    p_cliente UUID,
    p_proveedor UUID,
    p_porcentaje NUMERIC
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente)) THEN
        RAISE EXCEPTION 'Sin permiso para modificar descuentos de este cliente';
    END IF;
    IF p_porcentaje IS NULL OR p_porcentaje < 0 OR p_porcentaje > 100 THEN
        RAISE EXCEPTION 'Descuento fuera de rango';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM proveedores WHERE id = p_proveedor AND activo = TRUE AND borrado = FALSE
    ) THEN
        RAISE EXCEPTION 'El proveedor no existe o no está activo';
    END IF;

    INSERT INTO descuentos_cliente_proveedor (cliente_id, proveedor_id, descuento_porcentaje, creado_por)
    VALUES (p_cliente, p_proveedor, round(p_porcentaje, 2), auth.uid())
    ON CONFLICT (cliente_id, proveedor_id) WHERE borrado = FALSE
    DO UPDATE SET descuento_porcentaje = EXCLUDED.descuento_porcentaje,
                  actualizado_por = auth.uid(),
                  actualizado_at = now();
END;
$$;

CREATE OR REPLACE FUNCTION fn_upsert_descuento_categoria(
    p_cliente UUID,
    p_proveedor UUID,
    p_categoria UUID,
    p_porcentaje NUMERIC
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente)) THEN
        RAISE EXCEPTION 'Sin permiso para modificar descuentos de este cliente';
    END IF;
    IF p_porcentaje IS NULL OR p_porcentaje < 0 OR p_porcentaje > 100 THEN
        RAISE EXCEPTION 'Descuento fuera de rango';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM categorias WHERE id = p_categoria AND borrado = FALSE) THEN
        RAISE EXCEPTION 'La categoría no existe';
    END IF;

    INSERT INTO descuentos_cliente_categoria (cliente_id, proveedor_id, categoria_id, descuento_porcentaje, creado_por)
    VALUES (p_cliente, p_proveedor, p_categoria, round(p_porcentaje, 2), auth.uid())
    ON CONFLICT (cliente_id, proveedor_id, categoria_id) WHERE borrado = FALSE
    DO UPDATE SET descuento_porcentaje = EXCLUDED.descuento_porcentaje,
                  actualizado_por = auth.uid(),
                  actualizado_at = now();
END;
$$;

-- Producto: reutiliza la lógica del RPC existente de 0003 (INSERT + auditoria);
-- el trigger de historial de 0024 registra el cambio con el actor real.
CREATE OR REPLACE FUNCTION fn_upsert_descuento_producto(
    p_cliente UUID,
    p_producto UUID,
    p_porcentaje NUMERIC
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_row UUID;
BEGIN
    IF NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente)) THEN
        RAISE EXCEPTION 'Sin permiso para modificar descuentos de este cliente';
    END IF;
    IF p_porcentaje IS NULL OR p_porcentaje < 0 OR p_porcentaje > 100 THEN
        RAISE EXCEPTION 'Descuento fuera de rango';
    END IF;

    INSERT INTO descuentos_cliente_producto (cliente_id, producto_id, descuento_porcentaje, creado_por)
    VALUES (p_cliente, p_producto, round(p_porcentaje, 2), auth.uid())
    RETURNING id INTO v_row;

    INSERT INTO auditoria (tabla, registro_id, accion, realizado_por, datos_anteriores, datos_nuevos)
    VALUES ('descuentos_cliente_producto', v_row, 'INSERT', auth.uid(), NULL,
            (SELECT to_jsonb(d) FROM descuentos_cliente_producto d WHERE id = v_row));
END;
$$;

CREATE OR REPLACE FUNCTION fn_anular_descuento_general(p_cliente UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente)) THEN
        RAISE EXCEPTION 'Sin permiso para modificar descuentos de este cliente';
    END IF;

    UPDATE usuarios SET descuento_porcentaje = 0 WHERE id = p_cliente;
END;
$$;

CREATE OR REPLACE FUNCTION fn_anular_descuento_proveedor(p_cliente UUID, p_proveedor UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente)) THEN
        RAISE EXCEPTION 'Sin permiso para modificar descuentos de este cliente';
    END IF;

    UPDATE descuentos_cliente_proveedor
    SET borrado = TRUE, deleted_at = now(), actualizado_por = auth.uid(), actualizado_at = now()
    WHERE cliente_id = p_cliente AND proveedor_id = p_proveedor AND borrado = FALSE;
END;
$$;

CREATE OR REPLACE FUNCTION fn_anular_descuento_categoria(p_cliente UUID, p_proveedor UUID, p_categoria UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente)) THEN
        RAISE EXCEPTION 'Sin permiso para modificar descuentos de este cliente';
    END IF;

    UPDATE descuentos_cliente_categoria
    SET borrado = TRUE, deleted_at = now(), actualizado_por = auth.uid(), actualizado_at = now()
    WHERE cliente_id = p_cliente AND proveedor_id = p_proveedor AND categoria_id = p_categoria
      AND borrado = FALSE;
END;
$$;

GRANT EXECUTE ON FUNCTION fn_upsert_descuento_general(UUID, NUMERIC) TO authenticated;
GRANT EXECUTE ON FUNCTION fn_upsert_descuento_proveedor(UUID, UUID, NUMERIC) TO authenticated;
GRANT EXECUTE ON FUNCTION fn_upsert_descuento_categoria(UUID, UUID, UUID, NUMERIC) TO authenticated;
GRANT EXECUTE ON FUNCTION fn_upsert_descuento_producto(UUID, UUID, NUMERIC) TO authenticated;
GRANT EXECUTE ON FUNCTION fn_anular_descuento_general(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION fn_anular_descuento_proveedor(UUID, UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION fn_anular_descuento_categoria(UUID, UUID, UUID) TO authenticated;


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0027_ficha_cliente_proveedor.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0027: Ficha de cliente — categorías y productos POR PROVEEDOR
-- (docs/design/REQUISITOS_FICHA_CLIENTE.md §C)
--
-- * fn_categorias_proveedor(): categorías derivadas de los productos activos
--   del proveedor (producto_categoria ⋈ productos por proveedor_id),
--   deduplicadas y ordenadas por grupo/orden/nombre.
-- * fn_productos_proveedor(): productos con precio vigente de UN proveedor
--   para el buscador de descuentos por artículo; el precio final se calcula
--   con las condiciones del cliente (fn_calcular_precio).
--
-- Alcance (anillo 1, igual que los RPC 0026): el llamante debe ser admin o un
-- comercial que tenga el proveedor HABILITADO; para p_cliente se exige
-- fn_comercial_responsable (o admin). Sin esto, un comercial podría espiar
-- categorías/productos de proveedores ajenos.
-- ============================================================================

CREATE OR REPLACE FUNCTION fn_categorias_proveedor(p_proveedor UUID)
RETURNS TABLE (id UUID, nombre VARCHAR, clave VARCHAR, grupo VARCHAR, orden INTEGER)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NOT (
        fn_es_admin()
        OR EXISTS (
            SELECT 1 FROM comercial_proveedor cp
            WHERE cp.comercial_id = auth.uid()
              AND cp.proveedor_id = p_proveedor
              AND cp.habilitado
        )
    ) THEN
        RAISE EXCEPTION 'Sin acceso a este proveedor';
    END IF;

    RETURN QUERY
    SELECT DISTINCT c.id, c.nombre, c.clave, c.grupo, c.orden
    FROM producto_categoria pc
    JOIN productos p ON p.id = pc.producto_id
    JOIN categorias c ON c.id = pc.categoria_id
    WHERE p.proveedor_id = p_proveedor
      AND p.activo = TRUE
      AND p.borrado = FALSE
      AND pc.borrado = FALSE
      AND c.activo = TRUE
      AND c.borrado = FALSE
    ORDER BY c.grupo, c.orden, c.nombre;
END;
$$;

CREATE OR REPLACE FUNCTION fn_productos_proveedor(
    p_cliente   UUID DEFAULT NULL,
    p_proveedor UUID DEFAULT NULL,
    p_busqueda  TEXT DEFAULT NULL,
    p_limite    INT DEFAULT 40
)
RETURNS TABLE (
    producto_id  UUID,
    referencia   VARCHAR,
    nombre       VARCHAR,
    precio_base  NUMERIC,
    precio_final NUMERIC
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF p_proveedor IS NULL THEN
        RAISE EXCEPTION 'El proveedor es obligatorio';
    END IF;

    -- Mismo alcance que fn_catalogo_usuario_v2 para el cliente objetivo.
    IF p_cliente IS NOT NULL
       AND NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente)) THEN
        RAISE EXCEPTION 'Sin permiso para consultar las condiciones de ese cliente';
    END IF;

    -- El proveedor debe estar habilitado para el comercial efectivo.
    IF NOT (
        fn_es_admin()
        OR EXISTS (
            SELECT 1 FROM comercial_proveedor cp
            WHERE cp.comercial_id = auth.uid()
              AND cp.proveedor_id = p_proveedor
              AND cp.habilitado
        )
    ) THEN
        RAISE EXCEPTION 'Sin acceso a este proveedor';
    END IF;

    IF p_limite IS NULL OR p_limite <= 0 OR p_limite > 100 THEN
        p_limite := 100;
    END IF;

    RETURN QUERY
    SELECT v.producto_id,
           v.referencia,
           v.nombre,
           v.precio,
           COALESCE(d.precio_final, v.precio)
    FROM v_productos_precio_vigente v
    JOIN productos p ON p.id = v.producto_id
    LEFT JOIN LATERAL fn_calcular_precio(v.producto_id, p_cliente) d ON TRUE
    WHERE p.proveedor_id = p_proveedor
      AND (p_busqueda IS NULL
           OR v.nombre ILIKE '%' || p_busqueda || '%'
           OR v.referencia ILIKE '%' || p_busqueda || '%')
    ORDER BY v.nombre ASC
    LIMIT p_limite;
END;
$$;

GRANT EXECUTE ON FUNCTION fn_categorias_proveedor(UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION fn_productos_proveedor(UUID, UUID, TEXT, INT) TO authenticated;


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0028_historial_actor.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0028: fn_pedido_historial — historial de estados con el NOMBRE y ROL del
-- actor de cada cambio (decisión del usuario 10/11/2026: el admin opera
-- pedidos y TODA operación debe quedar atribuida a quien la hizo).
--
-- El trigger fn_pedido_registrar_historial (0001) ya guarda
-- cambiado_por = fn_app_user_id() en cada inserción y en cada cambio de
-- estado (confirmar/cancelar/avanzar, incluido el admin); este RPC expone
-- nombre y rol del actor sin dar acceso a la tabla usuarios (RLS) y con el
-- mismo alcance que fn_pedido_detalle: el cliente ve su pedido, el comercial
-- los de su cartera y el admin todos.
-- ============================================================================

CREATE OR REPLACE FUNCTION fn_pedido_historial(p_pedido UUID)
RETURNS TABLE (
    id              UUID,
    pedido_id       UUID,
    estado_anterior estado_pedido,
    estado_nuevo    estado_pedido,
    cambiado_por    UUID,
    actor_nombre    VARCHAR,
    actor_rol       rol_usuario,
    fecha_cambio    TIMESTAMPTZ,
    nota            TEXT
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT h.id,
           h.pedido_id,
           h.estado_anterior,
           h.estado_nuevo,
           h.cambiado_por,
           u.nombre,
           u.rol,
           h.fecha_cambio,
           h.nota
    FROM pedido_historial_estados h
    JOIN pedidos pe ON pe.id = h.pedido_id AND pe.borrado = FALSE
    LEFT JOIN usuarios u ON u.id = h.cambiado_por
    WHERE h.pedido_id = p_pedido
      AND (fn_es_admin()
           OR pe.cliente_id = auth.uid()
           OR fn_comercial_responsable(pe.cliente_id))
    ORDER BY h.fecha_cambio DESC, h.id DESC;
$$;

GRANT EXECUTE ON FUNCTION fn_pedido_historial(UUID) TO authenticated;


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0029_filtros_proveedor.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0029: RPC fn_filtros_proveedor — combustibles y categorías de un proveedor
--
-- Fuente de datos del menú lateral del catálogo en el camino de RED (sin
-- SQLite): devuelve los combustibles presentes y las categorías de los
-- productos PUBLICADOS de un proveedor (o de todos si p_proveedor es NULL).
-- SECURITY DEFINER: replica la visibilidad del catálogo público (productos
-- activos y no borrados); la LISTA de proveedores que puede elegir cada
-- cuenta la sigue dando fn_proveedores_visibles (0007/0022).
-- ============================================================================

CREATE OR REPLACE FUNCTION fn_filtros_proveedor(p_proveedor UUID DEFAULT NULL)
RETURNS TABLE (combustibles TEXT[], categorias JSONB)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT
        COALESCE(
            array_agg(DISTINCT c.combustible ORDER BY c.combustible)
                FILTER (WHERE c.combustible IS NOT NULL),
            '{}'::text[]
        ) AS combustibles,
        (
            SELECT COALESCE(
                jsonb_agg(
                    jsonb_build_object(
                        'id', c2.id,
                        'nombre', c2.nombre,
                        'clave', c2.clave,
                        'grupo', c2.grupo,
                        'orden', c2.orden,
                        'combustible', c2.combustible
                    )
                    ORDER BY c2.orden, c2.nombre
                ),
                '[]'::jsonb
            )
            FROM categorias c2
            WHERE c2.borrado = FALSE
              AND c2.id IN (
                  SELECT DISTINCT pc.categoria_id
                  FROM productos p2
                  JOIN producto_categoria pc
                    ON pc.producto_id = p2.id AND pc.borrado = FALSE
                  WHERE p2.borrado = FALSE
                    AND p2.activo = TRUE
                    AND (p_proveedor IS NULL OR p2.proveedor_id = p_proveedor)
              )
        ) AS categorias
    FROM productos p
    LEFT JOIN producto_categoria pc
        ON pc.producto_id = p.id AND pc.borrado = FALSE
    LEFT JOIN categorias c
        ON c.id = pc.categoria_id AND c.borrado = FALSE
    WHERE p.borrado = FALSE
      AND p.activo = TRUE
      AND (p_proveedor IS NULL OR p.proveedor_id = p_proveedor)
$$;

GRANT EXECUTE ON FUNCTION fn_filtros_proveedor(UUID) TO anon, authenticated;


-- >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>
-- FILE: 0030_catalogo_sin_precio.sql
-- <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
-- ============================================================================
-- 0030: el catálogo NUNCA devuelve productos sin precio vigente
--
-- Bug: 17 productos Eider activos (EID-031..078) sin ninguna fila en
-- producto_precios aparecían en fn_producto_detalle con precio NULL (la vista
-- v_productos_precio_vigente usa LEFT JOIN) y la app fallaba al añadirlos.
-- fn_catalogo_snapshot y fn_catalogo_usuario_v2 ya los excluían vía
-- `v.precio IS NOT NULL`, pero el invariante queda ahora EXPLÍCITO con un
-- AND EXISTS en las tres funciones (idempotente: CREATE OR REPLACE; copias de
-- las versiones vigentes 0013/0016/0009 con esa única adición).
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. fn_catalogo_snapshot (0013) + EXISTS de precio vigente.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_catalogo_snapshot()
RETURNS JSONB
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
SELECT jsonb_build_object(
    'version', (SELECT version + (SELECT (EXTRACT(EPOCH FROM now())::bigint / 86400)::int)
                FROM catalogo_version WHERE id = 1),
    'categorias', (
        SELECT COALESCE(jsonb_agg(
            jsonb_build_object(
                'id',          c.id,
                'nombre',      c.nombre,
                'clave',       c.clave,
                'grupo',       c.grupo,
                'orden',       c.orden,
                'combustible', to_jsonb(c.combustible)
            )
            ORDER BY c.orden, c.nombre
        ), '[]'::jsonb)
        FROM categorias c
        WHERE c.activo = TRUE AND c.borrado = FALSE
    ),
    'marcas', (
        SELECT COALESCE(jsonb_agg(
            jsonb_build_object('id', m.id, 'nombre', m.nombre)
            ORDER BY m.nombre
        ), '[]'::jsonb)
        FROM marcas m
        WHERE m.activo = TRUE AND m.borrado = FALSE
    ),
    'proveedores', (
        SELECT COALESCE(jsonb_agg(
            jsonb_build_object('id', p.id, 'nombre', p.nombre)
            ORDER BY p.nombre
        ), '[]'::jsonb)
        FROM proveedores p
        WHERE p.activo = TRUE AND p.borrado = FALSE
    ),
    'productos', (
        SELECT COALESCE(jsonb_agg(prod_obj ORDER BY ord1 DESC, ord2), '[]'::jsonb)
        FROM (
            SELECT
                jsonb_build_object(
                    'producto_id',         v.producto_id,
                    'referencia',          v.referencia,
                    'nombre',              v.nombre,
                    'slug',                to_jsonb(v.slug),
                    'descripcion',         to_jsonb(v.descripcion),
                    'tipo',                to_jsonb(t.nombre),
                    'marca_id',            to_jsonb(p.marca_id),
                    'proveedor_id',        to_jsonb(p.proveedor_id),
                    'proveedor_nombre',    to_jsonb(pr.nombre),
                    'activo',              p.activo,
                    'destacado',           p.destacado,
                    'etiqueta_energetica', to_jsonb(v.etiqueta_energetica),
                    'imagen_url',          to_jsonb((SELECT r.url FROM recursos r WHERE r.id = v.imagen_principal_id)),
                    'plano_url',           to_jsonb((SELECT r.url FROM recursos r WHERE r.id = v.imagen_plano_id)),
                    'precio_base',         v.precio,
                    'precios_transporte',  COALESCE((
                        SELECT jsonb_build_object(
                            'camion',     to_jsonb(pt.camion),
                            'palet',      to_jsonb(pt.palet),
                            'franquicia', to_jsonb(pt.franquicia)
                        )
                        FROM v_precios_transporte pt
                        WHERE pt.producto_id = v.producto_id
                    ), '{}'::jsonb),
                    'combustibles', (
                        SELECT COALESCE(jsonb_agg(DISTINCT c.combustible), '[]'::jsonb)
                        FROM producto_categoria pc
                        JOIN categorias c ON c.id = pc.categoria_id AND c.borrado = FALSE
                        WHERE pc.producto_id = v.producto_id
                          AND pc.borrado = FALSE
                          AND c.combustible IS NOT NULL
                    ),
                    'categorias', (
                        SELECT COALESCE(jsonb_agg(pc.categoria_id ORDER BY c.orden, c.nombre), '[]'::jsonb)
                        FROM producto_categoria pc
                        JOIN categorias c ON c.id = pc.categoria_id AND c.borrado = FALSE
                        WHERE pc.producto_id = v.producto_id AND pc.borrado = FALSE
                    ),
                    'datos', p.datos,
                    'galeria', (
                        SELECT COALESCE(jsonb_agg(
                            jsonb_build_object(
                                'url', r.url, 'alt', r.texto_alternativo,
                                'tipo', pr.tipo_en_producto, 'orden', pr.orden
                            ) ORDER BY pr.orden
                        ), '[]'::jsonb)
                        FROM producto_recurso pr
                        JOIN recursos r ON r.id = pr.recurso_id
                        WHERE pr.producto_id = v.producto_id
                          AND pr.borrado = FALSE AND r.borrado = FALSE
                    )
                ) AS prod_obj,
                p.destacado AS ord1,
                v.nombre    AS ord2
            FROM v_productos_precio_vigente v
            JOIN productos p ON p.id = v.producto_id
            LEFT JOIN tipos_producto t ON t.id = v.tipo_producto_id
            LEFT JOIN proveedores pr ON pr.id = p.proveedor_id AND pr.activo = TRUE AND pr.borrado = FALSE
            WHERE p.activo = TRUE
              AND p.borrado = FALSE
              AND v.precio IS NOT NULL
              -- 0030: invariante explícito — el producto tiene precio vigente.
              AND EXISTS (
                  SELECT 1 FROM producto_precios pr
                  WHERE pr.producto_id = p.id
                    AND pr.borrado = FALSE
                    AND pr.fecha_inicio <= now()
                    AND (pr.fecha_fin IS NULL OR pr.fecha_fin > now())
              )
              -- Coherencia con la visibilidad del catálogo (0007): un producto
              -- con proveedor inactivo o borrado NO se publica en el snapshot
              -- (el LEFT JOIN de arriba solo sirve para el nombre).
              AND (
                  p.proveedor_id IS NULL
                  OR EXISTS (
                      SELECT 1 FROM proveedores prv
                      WHERE prv.id = p.proveedor_id
                        AND prv.activo = TRUE
                        AND prv.borrado = FALSE
                  )
              )
        ) prods
    )
);
$$;

-- ---------------------------------------------------------------------------
-- 2. fn_catalogo_usuario_v2 (0016, con p_proveedor) + EXISTS de precio vigente.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_catalogo_usuario_v2(
    p_busqueda     TEXT DEFAULT NULL,
    p_combustible  TEXT DEFAULT NULL,
    p_categoria    UUID DEFAULT NULL,
    p_marca        UUID DEFAULT NULL,
    p_limite       INT DEFAULT 100,
    p_offset       INT DEFAULT 0,
    p_cliente      UUID DEFAULT NULL,
    p_proveedor    UUID DEFAULT NULL
)
RETURNS TABLE (
    producto_id        UUID,
    referencia         VARCHAR,
    nombre             VARCHAR,
    slug               VARCHAR,
    descripcion        TEXT,
    marca              VARCHAR,
    tipo               VARCHAR,
    categorias         TEXT[],
    etiqueta_energetica VARCHAR,
    destacado          BOOLEAN,
    precio_base        NUMERIC,
    precio_final       NUMERIC,
    descuento_pct      NUMERIC,
    descuento_origen   VARCHAR,
    moneda             CHAR,
    imagen_url         TEXT,
    proveedor_id       UUID,
    proveedor_nombre   VARCHAR,
    precios_transporte JSONB
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_cliente   UUID;
    v_comercial UUID;
    v_todo      BOOLEAN := FALSE;
BEGIN
    -- Un comercial puede consultar el catálogo con las condiciones de un
    -- cliente asignado (para crear pedidos en su nombre).
    IF p_cliente IS NOT NULL
       AND NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente)) THEN
        RAISE EXCEPTION 'Sin permiso para consultar las condiciones de ese cliente';
    END IF;

    IF fn_es_comercial() OR fn_es_admin() THEN
        v_cliente := p_cliente; -- NULL => precios base
    ELSE
        v_cliente := auth.uid();
        IF v_cliente IS NOT NULL
           AND NOT EXISTS (SELECT 1 FROM usuarios WHERE id = v_cliente AND rol = 'cliente' AND borrado = FALSE) THEN
            v_cliente := NULL;
        END IF;
    END IF;

    -- Visibilidad por proveedor: anónimo y admin sin cliente objetivo ven
    -- todo (v_todo); cliente → su id_comercial; comercial → él mismo;
    -- admin con p_cliente → el id_comercial de ese cliente. Si el comercial
    -- efectivo es NULL, solo se ven productos sin proveedor asignado.
    IF auth.uid() IS NULL OR (fn_es_admin() AND v_cliente IS NULL) THEN
        v_todo := TRUE;
        v_comercial := NULL;
    ELSIF v_cliente IS NOT NULL THEN
        SELECT id_comercial INTO v_comercial FROM usuarios WHERE id = v_cliente;
    ELSIF fn_es_comercial() THEN
        v_comercial := auth.uid();
    ELSE
        v_comercial := NULL;
    END IF;

    IF p_limite IS NULL OR p_limite <= 0 OR p_limite > 2000 THEN p_limite := 2000; END IF;
    IF p_offset IS NULL OR p_offset < 0 THEN p_offset := 0; END IF;

    RETURN QUERY
    SELECT
        v.producto_id,
        v.referencia,
        v.nombre,
        v.slug,
        v.descripcion,
        m.nombre,
        t.nombre,
        ARRAY(
            SELECT c2.nombre
            FROM producto_categoria pc2
            JOIN categorias c2 ON c2.id = pc2.categoria_id AND c2.borrado = FALSE
            WHERE pc2.producto_id = v.producto_id AND pc2.borrado = FALSE
            ORDER BY c2.orden, c2.nombre
        )::text[],
        v.etiqueta_energetica,
        p.destacado,
        v.precio,
        COALESCE(d.precio_final, v.precio),
        COALESCE(d.descuento_pct, 0),
        COALESCE(d.descuento_origen, 'ninguno'),
        v.moneda,
        (SELECT r.url FROM recursos r WHERE r.id = v.imagen_principal_id),
        p.proveedor_id,
        pr.nombre,
        COALESCE((
            SELECT jsonb_build_object(
                    'camion',     to_jsonb(pt.camion),
                    'palet',      to_jsonb(pt.palet),
                    'franquicia', to_jsonb(pt.franquicia)
                )
                FROM v_precios_transporte pt
                WHERE pt.producto_id = v.producto_id
            ), '{}'::jsonb)
    FROM v_productos_precio_vigente v
    JOIN productos p ON p.id = v.producto_id
    LEFT JOIN marcas m ON m.id = p.marca_id
    LEFT JOIN tipos_producto t ON t.id = v.tipo_producto_id
    LEFT JOIN proveedores pr ON pr.id = p.proveedor_id AND pr.activo = TRUE AND pr.borrado = FALSE
    LEFT JOIN LATERAL fn_calcular_precio(v.producto_id, v_cliente) d ON TRUE
    WHERE v.precio IS NOT NULL
      -- 0030: invariante explícito — el producto tiene precio vigente.
      AND EXISTS (
          SELECT 1 FROM producto_precios pr
          WHERE pr.producto_id = p.id
            AND pr.borrado = FALSE
            AND pr.fecha_inicio <= now()
            AND (pr.fecha_fin IS NULL OR pr.fecha_fin > now())
      )
      AND (p_busqueda IS NULL
           OR v.nombre ILIKE '%' || p_busqueda || '%'
           OR v.referencia ILIKE '%' || p_busqueda || '%')
      AND (p_combustible IS NULL
           OR EXISTS (
               SELECT 1 FROM producto_categoria pc
               JOIN categorias c ON c.id = pc.categoria_id AND c.borrado = FALSE
               WHERE pc.producto_id = v.producto_id
                 AND pc.borrado = FALSE
                 AND c.combustible = p_combustible
           )
           OR NOT EXISTS (
               SELECT 1 FROM producto_categoria pc2
               JOIN categorias c2 ON c2.id = pc2.categoria_id AND c2.borrado = FALSE
               WHERE pc2.producto_id = v.producto_id
                 AND pc2.borrado = FALSE
                 AND c2.combustible IS NOT NULL
           ))
      AND (p_categoria IS NULL OR EXISTS (
            SELECT 1 FROM producto_categoria pc
            WHERE pc.producto_id = v.producto_id
              AND pc.categoria_id = p_categoria
              AND pc.borrado = FALSE
          ))
      AND (p_marca IS NULL OR p.marca_id = p_marca)
      AND (p_proveedor IS NULL OR p.proveedor_id = p_proveedor)
      AND (p.proveedor_id IS NULL
           OR (
               EXISTS (
                   SELECT 1 FROM proveedores prv
                   WHERE prv.id = p.proveedor_id
                     AND prv.activo = TRUE
                     AND prv.borrado = FALSE
               )
               AND (
                   v_todo
                   OR (v_comercial IS NOT NULL AND EXISTS (
                       SELECT 1 FROM comercial_proveedor cp
                       WHERE cp.comercial_id = v_comercial
                         AND cp.proveedor_id = p.proveedor_id
                         AND cp.habilitado
                   ))
               )
           ))
    ORDER BY p.destacado DESC, v.nombre ASC
    LIMIT p_limite OFFSET p_offset;
END;
$$;

GRANT EXECUTE ON FUNCTION fn_catalogo_usuario_v2(TEXT, TEXT, UUID, UUID, INTEGER, INTEGER, UUID, UUID)
TO anon, authenticated;

-- ---------------------------------------------------------------------------
-- 3. fn_producto_detalle (0009) + EXISTS de precio vigente.
--    (Aquí estaba el fallo real: el detalle devolvía el producto con precio
--    NULL — el LEFT JOIN de la vista — y la app fallaba al añadirlo.)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_producto_detalle(p_producto UUID, p_cliente UUID DEFAULT NULL)
RETURNS TABLE (
    producto_id         UUID,
    referencia          VARCHAR,
    nombre              VARCHAR,
    slug                VARCHAR,
    descripcion         TEXT,
    marca               VARCHAR,
    tipo                VARCHAR,
    categorias          TEXT[],
    etiqueta_energetica VARCHAR,
    destacado           BOOLEAN,
    precio_base         NUMERIC,
    precio_final        NUMERIC,
    descuento_pct       NUMERIC,
    descuento_origen    VARCHAR,
    moneda              CHAR,
    imagen_url          TEXT,
    plano_url           TEXT,
    caracteristicas     JSONB,
    galeria             JSONB,
    proveedor_id        UUID,
    proveedor_nombre    VARCHAR,
    datos               JSONB,
    precios_transporte  JSONB
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_cliente   UUID;
    v_comercial UUID;
    v_proveedor UUID;
    v_todo      BOOLEAN := FALSE;
BEGIN
    IF NOT (fn_es_admin() OR EXISTS (
        SELECT 1 FROM productos WHERE id = p_producto AND borrado = FALSE AND activo = TRUE
    )) THEN
        RETURN; -- sin filas: producto no publicado
    END IF;

    IF p_cliente IS NOT NULL
       AND NOT (fn_es_admin() OR fn_comercial_responsable(p_cliente)) THEN
        RAISE EXCEPTION 'Sin permiso para consultar las condiciones de ese cliente';
    END IF;

    IF fn_es_comercial() OR fn_es_admin() THEN
        v_cliente := p_cliente;
    ELSE
        v_cliente := auth.uid();
    END IF;

    -- Visibilidad por proveedor: anónimo y admin sin cliente objetivo ven
    -- todo; cliente → su id_comercial; comercial → él mismo; admin con
    -- p_cliente → el id_comercial de ese cliente. El proveedor debe estar
    -- activo y no borrado; si el comercial efectivo es NULL o no lo tiene
    -- habilitado, el producto no está disponible.
    SELECT pr.proveedor_id INTO v_proveedor FROM productos pr WHERE pr.id = p_producto;
    IF v_proveedor IS NOT NULL THEN
        IF NOT EXISTS (
            SELECT 1 FROM proveedores prv
            WHERE prv.id = v_proveedor AND prv.activo = TRUE AND prv.borrado = FALSE
        ) THEN
            RAISE EXCEPTION 'Producto no disponible';
        END IF;

        IF auth.uid() IS NULL OR (fn_es_admin() AND v_cliente IS NULL) THEN
            v_todo := TRUE;
        ELSIF v_cliente IS NOT NULL THEN
            SELECT id_comercial INTO v_comercial FROM usuarios WHERE id = v_cliente;
        ELSIF fn_es_comercial() THEN
            v_comercial := auth.uid();
        ELSE
            v_comercial := NULL;
        END IF;

        IF NOT v_todo AND (v_comercial IS NULL OR NOT EXISTS (
            SELECT 1 FROM comercial_proveedor cp
            WHERE cp.comercial_id = v_comercial
              AND cp.proveedor_id = v_proveedor
              AND cp.habilitado
        )) THEN
            RAISE EXCEPTION 'Producto no disponible';
        END IF;
    END IF;

    RETURN QUERY
    SELECT
        v.producto_id,
        v.referencia,
        v.nombre,
        v.slug,
        v.descripcion,
        m.nombre,
        t.nombre,
        ARRAY(
            SELECT c2.nombre
            FROM producto_categoria pc2
            JOIN categorias c2 ON c2.id = pc2.categoria_id AND c2.borrado = FALSE
            WHERE pc2.producto_id = v.producto_id AND pc2.borrado = FALSE
            ORDER BY c2.orden, c2.nombre
        )::text[],
        v.etiqueta_energetica,
        p.destacado,
        v.precio,
        COALESCE(d.precio_final, v.precio),
        COALESCE(d.descuento_pct, 0),
        COALESCE(d.descuento_origen, 'ninguno'),
        v.moneda,
        (SELECT r.url FROM recursos r WHERE r.id = v.imagen_principal_id),
        (SELECT r.url FROM recursos r WHERE r.id = v.imagen_plano_id),
        (
            SELECT COALESCE(jsonb_agg(j), '[]'::jsonb)
            FROM (
                SELECT jsonb_build_object(
                    'clave',  c.clave,
                    'nombre', c.nombre,
                    'unidad', c.unidad,
                    'grupo',  c.grupo,
                    'orden',  c.orden,
                    'valor',  CASE c.tipo_dato
                        WHEN 'texto'    THEN to_jsonb(pcv.valor_texto)
                        WHEN 'numero'   THEN to_jsonb(pcv.valor_numero)
                        WHEN 'booleano' THEN to_jsonb(pcv.valor_booleano)
                    END
                ) AS j
                FROM producto_caracteristica pcv
                JOIN caracteristicas c ON c.id = pcv.caracteristica_id
                WHERE pcv.producto_id = v.producto_id
                  AND pcv.borrado = FALSE AND c.borrado = FALSE
                ORDER BY c.grupo, c.orden, c.nombre
            ) x
        ),
        (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'url', r.url, 'alt', r.texto_alternativo,
                    'tipo', pr.tipo_en_producto, 'orden', pr.orden
                ) ORDER BY pr.orden
            ), '[]'::jsonb)
            FROM producto_recurso pr
            JOIN recursos r ON r.id = pr.recurso_id
            WHERE pr.producto_id = v.producto_id
              AND pr.borrado = FALSE AND r.borrado = FALSE
        ),
        p.proveedor_id,
        pr.nombre,
        p.datos,
        COALESCE((
            SELECT jsonb_build_object(
                    'camion',     to_jsonb(pt.camion),
                    'palet',      to_jsonb(pt.palet),
                    'franquicia', to_jsonb(pt.franquicia)
                )
                FROM v_precios_transporte pt
                WHERE pt.producto_id = v.producto_id
            ), '{}'::jsonb)
    FROM v_productos_precio_vigente v
    JOIN productos p ON p.id = v.producto_id
    LEFT JOIN marcas m ON m.id = p.marca_id
    LEFT JOIN tipos_producto t ON t.id = v.tipo_producto_id
    LEFT JOIN proveedores pr ON pr.id = p.proveedor_id AND pr.activo = TRUE AND pr.borrado = FALSE
    LEFT JOIN LATERAL fn_calcular_precio(v.producto_id, v_cliente) d ON TRUE
    WHERE v.producto_id = p_producto
      -- 0030: invariante explícito — el producto tiene precio vigente; sin
      -- esta guarda el LEFT JOIN de la vista devolvía el detalle con precio
      -- NULL y la app fallaba al añadirlo.
      AND EXISTS (
          SELECT 1 FROM producto_precios pp
          WHERE pp.producto_id = p.id
            AND pp.borrado = FALSE
            AND pp.fecha_inicio <= now()
            AND (pp.fecha_fin IS NULL OR pp.fecha_fin > now())
      );
END;
$$;

GRANT EXECUTE ON FUNCTION fn_producto_detalle(UUID, UUID) TO anon, authenticated;


