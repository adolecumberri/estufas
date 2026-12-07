import { openDatabaseSync, type SQLiteDatabase } from 'expo-sqlite';

import { MONEDA } from '@/shared/constantes';
import { calcularPrecioFinal, type ReglasCuenta } from '@/shared/lib/precios';
import { supabase } from '@/shared/lib/supabase';
import type {
  Categoria,
  Combustible,
  GrupoDatos,
  ItemGaleria,
  Marca,
  ProductoCatalogo,
  ProductoDetalle,
  SnapshotCatalogo,
  ValorCaracteristica,
} from '@/shared/lib/types';

// ============================================================================
// Catálogo local (SQLite): el catálogo y las fichas se sirven desde una BD
// local tras descargar UNA vez el snapshot del servidor (RPC
// fn_catalogo_snapshot). Si la versión cambia (fn_catalogo_version) se vuelve
// a descargar. En plataformas sin SQLite (web sin wasm) obtenerBd() lanza un
// error claro y el hook cae al camino de red anterior.
// ============================================================================

const NOMBRE_BD = 'catalogo-local.db';

const SQL_ESQUEMA = `
CREATE TABLE IF NOT EXISTS meta (
  key TEXT PRIMARY KEY NOT NULL,
  value TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS categorias (
  id TEXT PRIMARY KEY NOT NULL,
  nombre TEXT NOT NULL,
  clave TEXT NOT NULL,
  grupo TEXT NOT NULL,
  orden INTEGER NOT NULL DEFAULT 0,
  combustible TEXT
);
CREATE TABLE IF NOT EXISTS marcas (
  id TEXT PRIMARY KEY NOT NULL,
  nombre TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS proveedores (
  id TEXT PRIMARY KEY NOT NULL,
  nombre TEXT NOT NULL,
  logo_url TEXT,
  solo_catalogo INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS productos (
  producto_id TEXT PRIMARY KEY NOT NULL,
  referencia TEXT NOT NULL,
  nombre TEXT NOT NULL,
  slug TEXT NOT NULL,
  descripcion TEXT,
  tipo TEXT,
  marca_id TEXT,
  marca_nombre TEXT,
  proveedor_id TEXT,
  proveedor_nombre TEXT,
  proveedor_solo_catalogo INTEGER NOT NULL DEFAULT 0,
  unidad_etiqueta TEXT NOT NULL DEFAULT 'ud',
  cantidad_minima INTEGER NOT NULL DEFAULT 1,
  destacado INTEGER NOT NULL DEFAULT 0,
  etiqueta_energetica TEXT,
  imagen_url TEXT,
  plano_url TEXT,
  precio_base REAL NOT NULL,
  precios_transporte TEXT,
  combustibles TEXT NOT NULL DEFAULT '[]',
  combustibles_pipe TEXT NOT NULL DEFAULT '|',
  categorias TEXT NOT NULL DEFAULT '[]',
  categorias_pipe TEXT NOT NULL DEFAULT '|',
  categorias_nombres TEXT NOT NULL DEFAULT '[]',
  datos TEXT NOT NULL DEFAULT '[]',
  galeria TEXT NOT NULL DEFAULT '[]',
  busqueda_normalizado TEXT NOT NULL DEFAULT '',
  activo INTEGER NOT NULL DEFAULT 1
);
CREATE INDEX IF NOT EXISTS ix_productos_orden ON productos (destacado, nombre);
`;

let bd: SQLiteDatabase | null = null;

// Abre (una sola vez) la BD y crea el esquema. Si la plataforma no soporta
// SQLite lanza un error claro que los hooks capturan para hacer fallback a red.
export function inicializarBd(): void {
  if (bd) return;
  try {
    bd = openDatabaseSync(NOMBRE_BD);
    bd.execSync('PRAGMA journal_mode = WAL;');
    bd.execSync(SQL_ESQUEMA);
    // Migración defensiva: BDs creadas con esquemas anteriores no tienen las
    // columnas nuevas. Cada ALTER se ejecuta aparte y si ya existe se ignora.
    const migraciones = [
      "ALTER TABLE productos ADD COLUMN galeria TEXT NOT NULL DEFAULT '[]';",
      "ALTER TABLE productos ADD COLUMN unidad_etiqueta TEXT NOT NULL DEFAULT 'ud';",
      'ALTER TABLE productos ADD COLUMN cantidad_minima INTEGER NOT NULL DEFAULT 1;',
      'ALTER TABLE productos ADD COLUMN proveedor_solo_catalogo INTEGER NOT NULL DEFAULT 0;',
      'ALTER TABLE proveedores ADD COLUMN logo_url TEXT;',
      'ALTER TABLE proveedores ADD COLUMN solo_catalogo INTEGER NOT NULL DEFAULT 0;',
    ];
    for (const sql of migraciones) {
      try {
        bd.execSync(sql);
      } catch {
        // la columna ya existe
      }
    }
  } catch (error) {
    bd = null;
    throw new Error(
      'El catálogo local (SQLite) no está disponible en esta plataforma: ' +
        (error instanceof Error ? error.message : String(error))
    );
  }
}

function obtenerBd(): SQLiteDatabase {
  inicializarBd();
  return bd as SQLiteDatabase;
}

// Normaliza texto para la búsqueda local: minúsculas y sin tildes (aproxima
// el ILIKE del servidor; la comparación se hace contra el texto ya
// normalizado de la columna busqueda_normalizado).
function normalizarTexto(texto: string): string {
  return texto
    .normalize('NFD')
    .replace(/[\u0300-\u036f]/g, '')
    .toLowerCase()
    .trim();
}

// Serializa una lista como '|a|b|' (o '|' si está vacía) para poder filtrar
// pertenencia con LIKE '%|valor|%' sin SQL dinámico.
function aPipe(valores: (string | null | undefined)[]): string {
  const presentes = valores.filter((v): v is string => Boolean(v));
  return presentes.length === 0 ? '|' : `|${presentes.join('|')}|`;
}

function parseJson<T>(texto: string | null): T | null {
  if (!texto) return null;
  try {
    return JSON.parse(texto) as T;
  } catch {
    // Una columna JSON corrupta en SQLite no debe fallar la pantalla, pero
    // tampoco pasar silenciosa: se deja rastro para diagnosticar la fila.
    console.warn('[catalogo-local] JSON corrupto ignorado:', texto.slice(0, 120));
    return null;
  }
}

export async function obtenerVersionLocal(): Promise<number | null> {
  const db = obtenerBd();
  const fila = db.getFirstSync<{ value: string }>('SELECT value FROM meta WHERE key = ?', [
    'version',
  ]);
  const numero = fila ? Number(fila.value) : NaN;
  return Number.isFinite(numero) ? numero : null;
}

// Sustituye TODO el contenido local por el snapshot del servidor (transacción).
// Las marcas y categorías se desnormalizan por nombre en cada fila de producto
// para poder devolver el ProductoCatalogo sin JOINs posteriores.
export function reemplazarSnapshot(snapshot: SnapshotCatalogo): void {
  const db = obtenerBd();
  const nombreMarca = new Map(snapshot.marcas.map((m) => [m.id, m.nombre]));
  const nombreCategoria = new Map(snapshot.categorias.map((c) => [c.id, c.nombre]));

  db.withTransactionSync(() => {
    db.execSync(
      'DELETE FROM productos; DELETE FROM categorias; DELETE FROM marcas; DELETE FROM proveedores;'
    );

    for (const c of snapshot.categorias) {
      db.runSync(
        'INSERT INTO categorias (id, nombre, clave, grupo, orden, combustible) VALUES (?, ?, ?, ?, ?, ?)',
        [c.id, c.nombre, c.clave, c.grupo, c.orden, c.combustible]
      );
    }
    for (const m of snapshot.marcas) {
      db.runSync('INSERT INTO marcas (id, nombre) VALUES (?, ?)', [m.id, m.nombre]);
    }
    for (const p of snapshot.proveedores) {
      db.runSync(
        'INSERT INTO proveedores (id, nombre, logo_url, solo_catalogo) VALUES (?, ?, ?, ?)',
        [p.id, p.nombre, p.logo_url ?? null, p.solo_catalogo ? 1 : 0]
      );
    }

    const SQL_PRODUCTO = `INSERT INTO productos (
      producto_id, referencia, nombre, slug, descripcion, tipo, marca_id,
      marca_nombre, proveedor_id, proveedor_nombre, proveedor_solo_catalogo,
      unidad_etiqueta, cantidad_minima, destacado,
      etiqueta_energetica, imagen_url, plano_url, precio_base,
      precios_transporte, combustibles, combustibles_pipe, categorias,
      categorias_pipe, categorias_nombres, datos, galeria,
      busqueda_normalizado, activo
    ) VALUES (${Array.from({ length: 28 }, () => '?').join(', ')})`;

    for (const pr of snapshot.productos) {
      const nombresCategorias = pr.categorias
        .map((id) => nombreCategoria.get(id))
        .filter((n): n is string => Boolean(n));
      db.runSync(SQL_PRODUCTO, [
        pr.producto_id,
        pr.referencia,
        pr.nombre,
        pr.slug,
        pr.descripcion,
        pr.tipo,
        pr.marca_id,
        pr.marca_id ? (nombreMarca.get(pr.marca_id) ?? null) : null,
        pr.proveedor_id,
        pr.proveedor_nombre,
        pr.proveedor_solo_catalogo ? 1 : 0,
        pr.unidad_etiqueta?.trim() || 'ud',
        Math.max(1, pr.cantidad_minima ?? 1),
        pr.destacado ? 1 : 0,
        pr.etiqueta_energetica,
        pr.imagen_url,
        pr.plano_url,
        pr.precio_base,
        JSON.stringify(pr.precios_transporte ?? {}),
        JSON.stringify(pr.combustibles ?? []),
        aPipe(pr.combustibles ?? []),
        JSON.stringify(pr.categorias ?? []),
        aPipe(pr.categorias ?? []),
        JSON.stringify(nombresCategorias),
        JSON.stringify(pr.datos ?? []),
        JSON.stringify(pr.galeria ?? []),
        normalizarTexto(`${pr.nombre} ${pr.referencia}`),
        pr.activo ? 1 : 0,
      ]);
    }

    db.runSync(
      "INSERT INTO meta (key, value) VALUES ('version', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
      [String(snapshot.version)]
    );
  });
}

// Comprueba la versión del servidor y descarga el snapshot solo si no hay
// copia local o la versión cambió (una sola llamada grande). Si la red falla
// y existe snapshot local se sigue sirviendo el local (modo offline).
export async function sincronizarCatalogo(): Promise<{ version: number; desdeRed: boolean }> {
  const local = await obtenerVersionLocal();
  const { data, error } = await supabase.rpc('fn_catalogo_version');
  if (error) {
    if (local !== null) return { version: local, desdeRed: false };
    throw new Error('No hay catálogo local y no se pudo contactar con el servidor.');
  }
  const version = typeof data === 'number' ? data : Number(data);
  if (local === null || version !== local) {
    const { data: datos, error: errorSnapshot } = await supabase.rpc('fn_catalogo_snapshot');
    if (errorSnapshot || !datos) {
      if (local !== null) return { version: local, desdeRed: false };
      throw new Error('No se pudo descargar el catálogo.');
    }
    const snapshot = datos as unknown as SnapshotCatalogo;
    try {
      reemplazarSnapshot(snapshot);
    } catch {
      // La transacción hace rollback y el catálogo viejo sigue intacto: se
      // sirve el local (offline). Sin copia local no hay nada que servir.
      if (local !== null) return { version: local, desdeRed: false };
      throw new Error('No se pudo guardar el catálogo local.');
    }
    return { version: snapshot.version, desdeRed: true };
  }
  return { version: local, desdeRed: false };
}

// Fila tal cual se guarda en SQLite (JSON en columnas TEXT).
export interface FilaProductoLocal {
  producto_id: string;
  referencia: string;
  nombre: string;
  slug: string;
  descripcion: string | null;
  tipo: string | null;
  marca_id: string | null;
  marca_nombre: string | null;
  proveedor_id: string | null;
  proveedor_nombre: string | null;
  proveedor_solo_catalogo: number;
  unidad_etiqueta: string;
  cantidad_minima: number;
  destacado: number;
  etiqueta_energetica: string | null;
  imagen_url: string | null;
  plano_url: string | null;
  precio_base: number;
  precios_transporte: string | null;
  combustibles: string;
  categorias: string;
  categorias_nombres: string;
  datos: string;
  galeria: string;
  activo: number;
}

export interface OpcionesConsulta {
  busqueda: string;
  combustible: Combustible | null;
  categoria: string | null;
  marca: string | null;
  pagina: number;
  limite: number;
  // null → sin filtro de proveedor (anónimo / admin sin cliente objetivo ven
  // todo); lista → productos sin proveedor + los proveedores habilitados.
  proveedoresVisibles: string[] | null;
  // Restringe a UN proveedor concreto (selector/vista de proveedor); se
  // aplica en SQL para que la paginación y hayMas sean correctos.
  proveedorId?: string | null;
}

// Filtros comunes de la consulta local (mismos criterios que
// fn_catalogo_usuario_v2: búsqueda normalizada sobre nombre/referencia,
// combustible con agnósticos, categoría por pertenencia, marca exacta y
// visibilidad/filtro de proveedor). Solo parámetros, nunca interpolación.
function construirFiltros(opciones: {
  busqueda: string;
  combustible: Combustible | null;
  categoria: string | null;
  marca: string | null;
  proveedoresVisibles: string[] | null;
  proveedorId?: string | null;
}): { condiciones: string[]; parametros: (string | number | null)[] } {
  const condiciones: string[] = ['activo = 1'];
  const parametros: (string | number | null)[] = [];

  const busquedaLimpia = opciones.busqueda.trim();
  if (busquedaLimpia) {
    condiciones.push('busqueda_normalizado LIKE ?');
    parametros.push(`%${normalizarTexto(busquedaLimpia)}%`);
  }
  // La búsqueda cruza combustibles (igual que el servidor).
  if (opciones.combustible && !busquedaLimpia) {
    condiciones.push("(combustibles_pipe LIKE ? OR combustibles_pipe = '|')");
    parametros.push(`%|${opciones.combustible}|%`);
  }
  if (opciones.categoria) {
    condiciones.push('categorias_pipe LIKE ?');
    parametros.push(`%|${opciones.categoria}|%`);
  }
  if (opciones.marca) {
    condiciones.push('marca_id = ?');
    parametros.push(opciones.marca);
  }
  if (opciones.proveedoresVisibles !== null) {
    const habilitados = opciones.proveedoresVisibles;
    if (habilitados.length === 0) {
      condiciones.push('proveedor_id IS NULL');
    } else {
      const huecos = habilitados.map(() => '?').join(', ');
      condiciones.push(`(proveedor_id IS NULL OR proveedor_id IN (${huecos}))`);
      parametros.push(...habilitados);
    }
  }
  // Filtro por un proveedor concreto (vista de proveedor).
  if (opciones.proveedorId != null) {
    condiciones.push('proveedor_id = ?');
    parametros.push(opciones.proveedorId);
  }

  return { condiciones, parametros };
}

// Consulta local paginada (compatibilidad: ya sin uso tras eliminar la
// paginación del catálogo — feedback 10/11/2026 — pero se conserva).
export function consultarCatalogo(opciones: OpcionesConsulta): {
  filas: FilaProductoLocal[];
  hayMas: boolean;
} {
  const db = obtenerBd();
  const { condiciones, parametros } = construirFiltros(opciones);

  const limite = Math.max(1, opciones.limite + 1); // +1 para saber si hay más
  const offset = Math.max(0, opciones.pagina) * opciones.limite;
  const filas = db.getAllSync<FilaProductoLocal>(
    `SELECT * FROM productos WHERE ${condiciones.join(' AND ')}
     ORDER BY destacado DESC, nombre ASC LIMIT ? OFFSET ?`,
    [...parametros, limite, offset]
  );
  return { filas: filas.slice(0, opciones.limite), hayMas: filas.length > opciones.limite };
}

// Consulta local COMPLETA (feedback 10/11/2026): todos los productos que
// cumplen los filtros, sin paginación. El snapshot completo ya vive en
// SQLite: el coste es una única lectura síncrona (Fansa: 1.364 filas).
export function consultarCatalogoCompleto(opciones: {
  busqueda: string;
  combustible: Combustible | null;
  categoria: string | null;
  marca: string | null;
  proveedoresVisibles: string[] | null;
  proveedorId?: string | null;
}): FilaProductoLocal[] {
  const db = obtenerBd();
  const { condiciones, parametros } = construirFiltros(opciones);
  return db.getAllSync<FilaProductoLocal>(
    `SELECT * FROM productos WHERE ${condiciones.join(' AND ')}
     ORDER BY destacado DESC, nombre ASC`,
    parametros
  );
}

export function obtenerProducto(id: string): FilaProductoLocal | null {
  const db = obtenerBd();
  return db.getFirstSync<FilaProductoLocal>('SELECT * FROM productos WHERE producto_id = ?', [id]);
}

// Filtros disponibles (catálogo local). Extensiones de la capa: el snapshot
// trae categorías y marcas y los hooks las sirven desde aquí.
export function obtenerCategorias(): Categoria[] {
  const db = obtenerBd();
  const filas = db.getAllSync<{
    id: string;
    nombre: string;
    clave: string;
    grupo: string;
    orden: number;
    combustible: string | null;
  }>('SELECT id, nombre, clave, grupo, orden, combustible FROM categorias ORDER BY orden, nombre');
  return filas.map((f) => ({
    id: f.id,
    nombre: f.nombre,
    clave: f.clave,
    grupo: f.grupo,
    orden: f.orden,
    combustible: (f.combustible as Combustible | null) ?? null,
  }));
}

export function obtenerMarcas(): Marca[] {
  const db = obtenerBd();
  return db.getAllSync<Marca>('SELECT id, nombre FROM marcas ORDER BY nombre');
}

// Combustibles y categorías presentes en los productos de UN proveedor (o de
// todos si proveedorId es null). Alimenta el menú lateral: con el proveedor
// activo solo se muestran las secciones de combustible y las categorías que
// existen en SUS productos. Conjunto COMPLETO del snapshot (sin búsqueda ni
// paginación), replicando la visibilidad de consultarCatalogo (solo productos
// activos y, cuando hay proveedor, solo los suyos).
export function obtenerFiltrosProveedor(proveedorId: string | null): {
  combustibles: Combustible[];
  categorias: Categoria[];
} {
  const db = obtenerBd();
  const filas =
    proveedorId === null
      ? db.getAllSync<{ combustibles: string; categorias: string }>(
          'SELECT combustibles, categorias FROM productos WHERE activo = 1'
        )
      : db.getAllSync<{ combustibles: string; categorias: string }>(
          'SELECT combustibles, categorias FROM productos WHERE activo = 1 AND proveedor_id = ?',
          [proveedorId]
        );

  const presentes = new Set<Combustible>();
  const idsCategoria = new Set<string>();
  for (const f of filas) {
    for (const c of parseJson<Combustible[]>(f.combustibles) ?? []) presentes.add(c);
    for (const id of parseJson<string[]>(f.categorias) ?? []) idsCategoria.add(id);
  }

  // El orden de las secciones lo fija la constante COMBUSTIBLES; la presencia
  // de cada combustible la fijan los datos del proveedor.
  const combustibles = (['pellets', 'lena'] as const).filter((c) => presentes.has(c));
  const categorias = obtenerCategorias().filter((c) => idsCategoria.has(c.id));
  return { combustibles, categorias };
}

const preciosTransporte = (fila: FilaProductoLocal) =>
  parseJson<{ camion: number | null; palet: number | null; franquicia: number | null }>(
    fila.precios_transporte
  );

// Fila local → ProductoCatalogo con el precio calculado por las reglas de la
// cuenta (calcularPrecioFinal replica fn_calcular_precio).
export function filaAProductoCatalogo(
  fila: FilaProductoLocal,
  reglas: ReglasCuenta | null
): ProductoCatalogo {
  const combustibles = parseJson<Combustible[]>(fila.combustibles) ?? [];
  const { precio_final, descuento_pct, descuento_origen } = calcularPrecioFinal(
    fila.precio_base,
    reglas,
    {
      producto_id: fila.producto_id,
      combustibles,
      // 0025: las reglas de categoría/proveedor se acotan al proveedor del
      // producto y a sus categorías (el snapshot ya trae ambos).
      proveedor_id: fila.proveedor_id ?? null,
      categorias: parseJson<string[]>(fila.categorias) ?? [],
    }
  );
  return {
    producto_id: fila.producto_id,
    referencia: fila.referencia,
    nombre: fila.nombre,
    slug: fila.slug,
    descripcion: fila.descripcion,
    marca: fila.marca_nombre,
    tipo: fila.tipo,
    categorias: parseJson<string[]>(fila.categorias_nombres) ?? [],
    etiqueta_energetica: fila.etiqueta_energetica,
    destacado: Boolean(fila.destacado),
    precio_base: fila.precio_base,
    precio_final,
    descuento_pct,
    descuento_origen,
    moneda: MONEDA.codigo, // el snapshot no trae moneda: se asume la de la app
    imagen_url: fila.imagen_url,
    proveedor_id: fila.proveedor_id,
    proveedor_nombre: fila.proveedor_nombre,
    precios_transporte: preciosTransporte(fila) ?? null,
    unidad_etiqueta: fila.unidad_etiqueta?.trim() || 'ud',
    cantidad_minima: Math.max(1, fila.cantidad_minima || 1),
    proveedor_solo_catalogo: Boolean(fila.proveedor_solo_catalogo),
  };
}

// Fila local → ProductoDetalle. El snapshot no trae características (se
// reconstruyen desde `datos` para que la ficha siga mostrando los datos
// técnicos); la galería sí llega en el snapshot (misma forma que
// fn_producto_detalle) y se devuelve tal cual.
export function filaAProductoDetalle(
  fila: FilaProductoLocal,
  reglas: ReglasCuenta | null
): ProductoDetalle {
  const base = filaAProductoCatalogo(fila, reglas);
  const datos = parseJson<GrupoDatos[]>(fila.datos) ?? [];
  const caracteristicas: ValorCaracteristica[] = datos.flatMap((g) =>
    g.filas.map((f, orden) => ({
      clave: f.clave,
      nombre: f.nombre,
      unidad: f.unidad,
      grupo: g.grupo,
      orden,
      valor: f.valor ?? '',
    }))
  );
  const crudas =
    parseJson<{ url: string; alt: string | null; tipo: string | null; orden: number | null }[]>(
      fila.galeria
    ) ?? [];
  const galeria: ItemGaleria[] = crudas.map((g) => ({
    url: g.url,
    alt: g.alt ?? null,
    tipo: g.tipo ?? '',
    orden: g.orden ?? 0,
  }));
  return { ...base, plano_url: fila.plano_url, caracteristicas, galeria, datos };
}
