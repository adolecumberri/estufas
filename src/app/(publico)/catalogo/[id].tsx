import { router, useLocalSearchParams } from 'expo-router';
import { vars } from 'nativewind';
import * as React from 'react';

import { ErrorView, LoadingView } from '@/shared/componentes/estados';
import { ScreenScroll } from '@/shared/componentes/screen';
import { useAuth } from '@/features/auth/use-auth';
import { useSolicitud } from '@/features/carrito/contexto';
import { ProductoDetalleVista } from '@/features/catalogo/componentes/producto-detalle-vista';
import { useProducto } from '@/features/catalogo/hooks/use-producto';
import { useProveedorActivo } from '@/features/catalogo/proveedor-activo-contexto';
import { tripletProveedor, tripletTextoSobreProveedor } from '@/shared/lib/colores-proveedor';
import { formatUnidad } from '@/shared/lib/format';

export default function ProductoDetalle() {
  const { id, origen: origenParam } = useLocalSearchParams<{ id: string; origen?: string }>();
  const origen = origenParam ?? 'Catálogo';
  const { session, perfil } = useAuth();
  const { clienteObjetivoId, anadir, aviso, limpiarAviso } = useSolicitud();
  const { proveedores, activo: proveedorActivo } = useProveedorActivo();
  const { producto, cargando, error } = useProducto(id, clienteObjetivoId);

  const proveedorDelProducto = producto?.proveedor_id
    ? (proveedores.find((p) => p.id === producto.proveedor_id) ?? proveedorActivo)
    : proveedorActivo;
  const colorProveedor = proveedorDelProducto?.color ?? null;

  // Variables CSS siempre presentes desde el primer render (evita crash de
  // NativeWind al añadir vars() tras el primer render).
  const estiloTema = vars({
    '--primary': tripletProveedor(colorProveedor),
    '--primary-foreground': tripletTextoSobreProveedor(colorProveedor),
  });

  const minimo = Math.max(1, producto?.cantidad_minima ?? 1);
  const unidad = formatUnidad(producto?.unidad_etiqueta);
  const esSoloCatalogo = Boolean(
    producto?.proveedor_solo_catalogo || proveedorDelProducto?.solo_catalogo
  );
  const esUnicoProveedor = proveedores.length === 1;

  const [cantidad, setCantidad] = React.useState(minimo);

  React.useEffect(() => {
    setCantidad(minimo);
  }, [producto?.producto_id, minimo]);

  if (cargando) {
    return (
      <ScreenScroll style={estiloTema}>
        <LoadingView texto="Cargando producto…" />
      </ScreenScroll>
    );
  }

  if (!producto || error) {
    return (
      <ScreenScroll style={estiloTema}>
        <ErrorView mensaje={error ?? 'Producto no disponible.'} />
      </ScreenScroll>
    );
  }

  const anadirASolicitud = () => {
    if (!session) {
      router.push('/acceso');
      return;
    }
    anadir({
      producto_id: producto.producto_id,
      referencia: producto.referencia,
      nombre: producto.nombre,
      cantidad: Math.max(minimo, cantidad),
      precio_base: producto.precio_base,
      precio_final: producto.precio_final,
      descuento_pct: producto.descuento_pct,
      descuento_origen: producto.descuento_origen,
      imagen_url: producto.imagen_url,
      proveedor_id: producto.proveedor_id,
      proveedor_nombre: producto.proveedor_nombre,
      unidad_etiqueta: unidad,
      cantidad_minima: minimo,
    });
  };

  return (
    <ProductoDetalleVista
      producto={producto}
      origen={origen}
      session={Boolean(session)}
      esAdmin={perfil?.rol === 'admin'}
      esSoloCatalogo={esSoloCatalogo}
      esUnicoProveedor={esUnicoProveedor}
      clienteObjetivoId={clienteObjetivoId}
      aviso={aviso}
      limpiarAviso={limpiarAviso}
      cantidad={cantidad}
      setCantidad={setCantidad}
      onAnadir={anadirASolicitud}
      estiloTema={estiloTema}
    />
  );
}
