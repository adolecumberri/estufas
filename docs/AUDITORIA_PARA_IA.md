# Contexto para auditoría externa (copiar/pegar a otra IA)

Proyecto: **"Brasa y Verde"** — app Expo (React Native + web) con backend Supabase
(Postgres + PostgREST + Auth). Catálogo B2B multi-proveedor de estufas,
combustibles y accesorios, con roles cliente/comercial/admin, carrito, pedidos con
estados, cartera y descuentos por proveedor/categoría/producto.

## package.json

```json
{
  "name": "estufas",
  "main": "expo-router/entry",
  "scripts": {
    "start": "expo start",
    "typecheck": "tsc --noEmit",
    "lint": "eslint src",
    "format": "prettier --write .",
    "verify": "npm run typecheck && npm run lint && npx expo export --platform android --no-bytecode --output-dir .tmp-verify"
  },
  "dependencies": {
    "@expo/vector-icons": "^15.0.2",
    "@react-native-async-storage/async-storage": "2.2.0",
    "@rn-primitives/label": "1.5.2", "@rn-primitives/portal": "1.5.2",
    "@rn-primitives/separator": "1.5.2", "@rn-primitives/slot": "1.5.2",
    "@rn-primitives/types": "1.5.2",
    "@supabase/supabase-js": "^2.45.0",
    "class-variance-authority": "^0.7.1", "clsx": "^2.1.1",
    "expo": "^57.0.0", "expo-constants": "~57.0.22", "expo-font": "~57.0.4",
    "expo-image": "~57.0.5", "expo-linking": "~57.0.13", "expo-router": "~57.0.28",
    "expo-splash-screen": "~57.0.10", "expo-sqlite": "~57.0.4",
    "expo-status-bar": "~57.0.1", "expo-system-ui": "~57.0.4",
    "expo-web-browser": "~57.0.3", "lucide-react-native": "^1.21.0",
    "nativewind": "^4.2.2", "react": "19.2.3", "react-dom": "19.2.3",
    "react-native": "0.86.3", "react-native-gesture-handler": "~2.32.0",
    "react-native-reanimated": "4.5.1", "react-native-safe-area-context": "~5.7.0",
    "react-native-screens": "~4.26.0", "react-native-svg": "15.15.4",
    "react-native-web": "~0.21.0", "react-native-worklets": "0.10.1",
    "tailwind-merge": "^3.5.0", "tailwindcss-animate": "^1.0.7"
  },
  "devDependencies": {
    "@babel/core": "^7.26.0", "@types/react": "~19.2.0",
    "eslint": "^9.39.5", "eslint-config-expo": "^58.0.4",
    "prettier": "^3.9.10", "tailwindcss": "^3.4.14", "typescript": "~6.0.3"
  }
}
```

## Estructura de src/ (arquitectura por features)

```
src/
  app/                     rutas expo-router (delgadas)
    (publico)/             index (catálogo), catalogo/[id], catalogo/proveedor/[id], acceso, registro
    (carrito)/             solicitud
    (cliente)/             pedidos, pedidos/[id]
    (comercial)/           cartera, cartera/[id]
    (gestion)/gestion/     index, comerciales, comerciales/[id], proveedores
    dev/acceso.tsx         selector de usuario para desarrollo
    _layout.tsx
  features/
    catalogo/  { componentes, hooks, lib, screens, proveedor-activo-contexto.tsx, use-cambio-proveedor.ts }
    carrito/   { contexto.tsx, use-cliente-objetivo.ts }
    pedidos/   { hooks }
    cartera/   { componentes, hooks }
    auth/      { contexto.tsx, use-auth.ts }
    admin/     { hooks }
  shared/
    ui/          primitivas estilo shadcn (button, text, card, input, badge, chip,
                 confirm-dialog, form-modal, form-field, icon-button, stepper, ...)
    componentes/ Screen, ScreenScroll, ScreenHeader, SectionTitle, EmptyState,
                 LoadingView, ErrorView, ListCard, StatCard, BannerContexto, AccionCuenta
    seguridad/   capacidades.ts (mapa de capacidades en cascada), use-permisos.ts, guard-ruta.tsx
    navegacion/  nav-inferior.tsx
    lib/         supabase.ts, supabase-seguro.ts, cache.ts, precios.ts, alcance.ts,
                 navegacion.ts, theme.ts, format.ts, utils.ts, types.ts,
                 database.types.ts (generado), colores-proveedor.ts, interop-expo-image.ts
    constantes/index.ts
  global.css (tokens NativeWind/Tailwind)
```

## Base de datos (Postgres/Supabase)

Enums: `rol_usuario` (cliente|comercial|admin), `estado_pedido`
(solicitado|confirmado|en_preparacion|completado|cancelado), `tipo_cliente`
(particular|empresa), `tipo_recurso`, `tipo_dato_caracteristica`.

Tablas (todas con borrado lógico `borrado`/`deleted_at`/`deleted_by` y auditoría):

- **usuarios** (id=auth.users, nombre, apellidos, email, telefono, rol, tipo_cliente,
  razon_social, nif_cif, direccion/cp/ciudad/provincia/pais facturación,
  id_comercial→usuarios, descuento_porcentaje general, **es_catalogo_general**,
  activo, borrado, timestamps)
- **proveedores** (id, nombre, nif, email, telefono, icono('flame'|'flower'|…),
  color(hex), activo, borrado)
- **comercial_proveedor** (comercial_id→usuarios, proveedor_id→proveedores,
  habilitado, creado_por)
- **productos** (id, referencia, nombre, slug, descripcion, tipo_producto_id,
  marca_id, etiqueta_energetica, imagen_principal_id/imagen_plano_id→recursos,
  destacado, activo, proveedor_id→proveedores, datos JSONB, borrado)
- **producto_precios** (producto_id, precio, moneda, fecha_inicio, fecha_fin,
  creado_por, borrado) — precio vigente = fecha_inicio<=now()<fecha_fin
- **producto_precios_transporte** (producto_id, camion, palet, franquicia)
- **producto_categoria** (producto_id, categoria_id) · **producto_recurso**
  (producto_id, recurso_id, orden) · **producto_caracteristica**
  (producto_id, caracteristica_id, valor_texto/numero/booleano)
- **categorias** (id, clave, nombre, grupo, combustible('pellets'|'lena'|null),
  orden, activo) · **marcas** · **tipos_producto** · **caracteristicas**
  (tipo_dato, grupo…) · **caracteristica_tipo_producto** · **recursos**
  (nombre, url, tipo_recurso, mime_type, tamano_bytes, metadata)
- **descuentos_cliente_producto** (cliente_id, producto_id, descuento_porcentaje,
  fecha_inicio/fin, creado_por, borrado)
- **descuentos_cliente_combustible** (cliente_id, combustible, %, fechas) — LEGACY,
  retirado del cálculo de precios
- **descuentos_cliente_proveedor** (cliente_id, proveedor_id, %,
  creado_por/at, actualizado_por/at, borrado)
- **descuentos_cliente_categoria** (cliente_id, proveedor_id, categoria_id, %, …)
- **descuentos_historial** (id serial, cliente_id, proveedor_id/categoria_id/
  producto_id nullable, nivel('general'|'proveedor'|'categoria'|'producto'),
  accion('crear'|'actualizar'|'anular'), descuento_porcentaje, actor_id,
  actor_rol, created_at) — triggers en las 4 fuentes
- **promociones_tienda** (nombre, %, fecha_inicio/fin, activa)
- **pedidos** (id, numero_pedido identity, cliente_id, creado_por, comercial_id,
  proveedor_id, estado, fecha_pedido, observaciones, moneda='EUR', borrado)
- **pedido_lineas** (pedido_id, producto_id, referencia_producto, nombre_producto,
  cantidad, precio_unitario, descuento_porcentaje, descuento_importe,
  descuento_origen, iva_porcentaje, base_imponible, cuota_iva, total_linea)
- **pedido_historial_estados** (pedido_id, estado_anterior, estado_nuevo,
  cambiado_por, fecha_cambio, nota)
- **auditoria** · **catalogo_version** (versión del snapshot local)

Vistas: `v_productos_precio_vigente`, `v_precios_transporte`,
`v_descuentos_cliente_producto_vigentes`, `v_descuentos_cliente_combustible_vigentes`,
`v_promociones_tienda_vigentes`.

### RLS (resumen)
Cliente: lee sus filas (usuarios, pedidos, líneas, descuentos propios).
Comercial: lee/escribe clientes de su cartera (`usuarios.id_comercial = auth.uid()`)
y descuentos de esos clientes. Admin: lectura/escritura total. Anónimo: solo
catálogo vía RPC (`fn_catalogo_usuario_v2`) y `fn_proveedores_visibles`.
Las escrituras pasan por RPC `SECURITY DEFINER` con validación de alcance.

### Funciones (RPC principales)
Catálogo: `fn_catalogo_usuario_v2(p_busqueda,p_categoria,p_combustible,p_marca,
p_cliente,p_proveedor,p_limite,p_offset)`, `fn_producto_detalle(p_producto,p_cliente)`,
`fn_catalogo_snapshot()`, `fn_catalogo_version()`, `fn_filtros_proveedor(p_proveedor)`,
`fn_categorias_proveedor(p_proveedor)`, `fn_productos_proveedor(p_cliente,p_proveedor,p_busqueda,p_limite)`.

Precios: `fn_calcular_precio(p_producto,p_cliente)` (precedencia: producto >
categoría del proveedor > proveedor > general; promos último recurso),
`fn_calcular_lineas(p_cliente,p_lineas)`, `fn_descuentos_cuenta(p_cliente)`.

Pedidos: `crear_pedido(p_cliente_id,p_lineas,p_observaciones)`,
`editar_pedido`, `confirmar_pedido`, `avanzar_pedido(p_estado)`, `cancelar_pedido`,
`ajustar_descuento_linea`, `fn_pedido_detalle(p_pedido)`,
`fn_pedido_historial(p_pedido)`.

Descuentos: `fn_upsert_descuento_{general,proveedor,categoria,producto}`,
`fn_anular_descuento_{general,proveedor,categoria}`, `asignar_descuento_cliente*`,
`anular_descuento_cliente*`.

Admin/proveedores: `crear_comercial`, `asignar_comercial`,
`asignar_proveedor_comercial`, `desasignar_proveedor_comercial`,
`habilitar_proveedor_comercial`, `crear_proveedor`, `actualizar_proveedor`,
`actualizar_precio`, `fn_proveedores_visibles`, `fn_comercial_defecto`,
`fn_asignar_comercial_defecto`, `fn_es_admin`, `fn_es_comercial`,
`fn_rol_usuario`, `fn_app_user_id`, `fn_comercial_responsable`.

### Migraciones (30)
`0001` esquema base · `0002` auth/RLS/triggers · `0003` RPCs · `0004` precios ·
`0005` combustible · `0006` descuentos combustible · `0007` proveedores ·
`0008` origen combustible en líneas · `0009` datos JSONB + precios transporte ·
`0010` registro seguro (rol cliente forzado) · `0011` proveedores solo admin ·
`0012` bloqueo productos en pedidos · `0013` catálogo local (versión + snapshot) ·
`0014` 2 proveedores + crear_comercial · `0016` catálogo por proveedor ·
`0017` icono proveedor · `0018` color proveedor · `0019` proveedores visibles
con icono/color · `0020` catálogo general (comercial por defecto) ·
`0021` asignación comercial por defecto · `0022` visibles del defecto ·
`0023` creador del pedido + fn_pedido_detalle · `0024` descuentos por
proveedor/categoría + historial · `0025` precedencia · `0026` RPCs descuentos ·
`0027` categorías/productos por proveedor · `0028` historial con actor ·
`0029` fn_filtros_proveedor · `0030` excluir productos sin precio vigente.

## Calidad actual
`tsc --noEmit` limpio · ESLint 0 errores · Prettier · **pgTAP: 15 ficheros /
99 asserts en verde** (`supabase test db`) · desloppify strict score 77.7/100.
