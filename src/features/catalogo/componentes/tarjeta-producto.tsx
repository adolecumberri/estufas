import { Image } from 'expo-image';
import { router } from 'expo-router';
import { Minus, Plus } from 'lucide-react-native';
import * as React from 'react';
import { Pressable, View } from 'react-native';

import { Card } from '@/shared/ui/card';
import { StepperCantidad } from '@/shared/ui/stepper';
import { Text } from '@/shared/ui/text';
import { RUTAS } from '@/shared/constantes';
import { useAuth } from '@/features/auth/use-auth';
import { formatEUR, formatPct, formatUnidad } from '@/shared/lib/format';
import { esVarianteProductoEditorial } from '@/shared/lib/settings';
import { useColoresIcono } from '@/shared/lib/theme';
import { fuenteImagen } from '@/features/catalogo/lib/imagenes';
import type { LineaSolicitud, ProductoCatalogo } from '@/shared/lib/types';

const CANTIDAD_MAX = 999;

interface PropsTarjeta {
  producto: ProductoCatalogo;
  origen?: string;
  onAnadir: (linea: LineaSolicitud) => void;
  soloCatalogo?: boolean;
  mostrarProveedor?: boolean;
}

// Tarjeta de producto del catálogo con dos variantes configurables en
// `settings.env` (EXPO_PUBLIC_PRODUCT_UI_VARIANT = clasica | editorial).
// `onAnadir` llega por prop estable para que React.memo evite re-renderizar
// toda la rejilla con cada cambio del carrito.
function TarjetaProducto({
  producto,
  origen,
  onAnadir,
  soloCatalogo = false,
  mostrarProveedor = true,
}: PropsTarjeta) {
  const { session, perfil } = useAuth();
  const colores = useColoresIcono();
  const minimo = Math.max(1, producto.cantidad_minima ?? 1);
  const unidad = formatUnidad(producto.unidad_etiqueta);
  const [cantidad, setCantidad] = React.useState(minimo);

  React.useEffect(() => {
    setCantidad((actual) => Math.max(minimo, actual));
  }, [minimo]);

  // El admin navega el catálogo en SOLO LECTURA; en proveedores `solo_catalogo`
  // se omiten limpiamente todos los controles de compra (modo escaparate).
  const esAdmin = perfil?.rol === 'admin';
  const esSoloCatalogo = Boolean(soloCatalogo || producto.proveedor_solo_catalogo);
  const permitePedir = !esAdmin && !esSoloCatalogo;

  const abrirDetalle = () =>
    router.push(
      `/catalogo/${producto.producto_id}${origen ? '?origen=' + encodeURIComponent(origen) : ''}`
    );

  const anadirAlPedido = () => {
    if (!session) {
      router.push(RUTAS.login);
      return;
    }
    const linea: LineaSolicitud = {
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
    };
    onAnadir(linea);
  };

  if (esVarianteProductoEditorial) {
    const etiquetaFormato =
      minimo > 1 ? `Mín. ${minimo} ${unidad}` : unidad !== 'ud' ? `Por ${unidad}` : null;

    return (
      <Pressable onPress={abrirDetalle} className="max-w-[50%] flex-1 active:opacity-85">
        <Card className="flex-1 justify-between gap-0 overflow-hidden rounded-xl border border-border bg-card p-0 shadow-sm">
          {/* Imagen protagonista a sangre con badges limpios */}
          <View>
            <View className="relative aspect-square w-full overflow-hidden bg-muted">
              <Image
                source={fuenteImagen(producto.imagen_url)}
                className="h-full w-full"
                contentFit="cover"
                transition={200}
              />
              {producto.descuento_pct > 0 && (
                <View className="absolute left-2 top-2 rounded-full bg-primary px-2 py-0.5">
                  <Text className="text-[10px] font-bold text-primary-foreground">
                    -{formatPct(producto.descuento_pct)}
                  </Text>
                </View>
              )}
              {producto.etiqueta_energetica && (
                <View className="absolute right-2 top-2 rounded-full bg-emerald-600 px-2 py-0.5">
                  <Text className="text-[10px] font-bold text-white">
                    {producto.etiqueta_energetica}
                  </Text>
                </View>
              )}
              {etiquetaFormato && (
                <View className="absolute bottom-2 left-2 rounded-md bg-background/90 px-2 py-0.5">
                  <Text numberOfLines={1} className="text-[10px] font-medium text-foreground">
                    {etiquetaFormato}
                  </Text>
                </View>
              )}
            </View>

            {/* Jerarquía tipográfica editorial */}
            <View className="gap-1 px-3 pt-2.5">
              <Text numberOfLines={1} className="text-[11px] text-muted-foreground">
                {mostrarProveedor && producto.proveedor_nombre
                  ? `${producto.referencia} · ${producto.proveedor_nombre}`
                  : `Ref. ${producto.referencia}`}
              </Text>
              <Text
                numberOfLines={2}
                className="text-sm font-semibold leading-snug text-foreground"
              >
                {producto.nombre}
              </Text>
            </View>
          </View>

          {/* Precio destacado + barra de compra compacta (una sola fila) */}
          <View className="gap-2 px-3 pb-3 pt-2">
            <View className="gap-0.5">
              <View className="flex-row flex-wrap items-baseline gap-x-1.5">
                <Text className="text-base font-bold text-foreground">
                  {formatEUR(producto.precio_final)}
                </Text>
                {unidad !== 'ud' && (
                  <Text className="text-xs font-medium text-muted-foreground">/ {unidad}</Text>
                )}
              </View>
              <View className="flex-row items-center gap-1.5">
                {producto.descuento_pct > 0 && (
                  <Text className="text-[11px] text-muted-foreground line-through">
                    {formatEUR(producto.precio_base)}
                  </Text>
                )}
                <Text className="text-[10px] text-muted-foreground">Sin IVA</Text>
              </View>
            </View>

            {session && permitePedir && (
              <View className="flex-row items-center gap-1.5">
                <Pressable
                  onPress={(e) => e.stopPropagation()}
                  className="flex-row items-center rounded-lg border border-border bg-background"
                >
                  <Pressable
                    accessibilityRole="button"
                    accessibilityLabel={`Reducir cantidad de ${producto.nombre}`}
                    onPress={() => setCantidad((c) => Math.max(minimo, c - 1))}
                    className="p-1.5 active:bg-accent"
                  >
                    <Minus size={12} color={colores.primerPlano} />
                  </Pressable>
                  <Text className="min-w-6 text-center text-xs font-semibold">{cantidad}</Text>
                  <Pressable
                    accessibilityRole="button"
                    accessibilityLabel={`Aumentar cantidad de ${producto.nombre}`}
                    onPress={() => setCantidad((c) => Math.min(CANTIDAD_MAX, c + 1))}
                    className="p-1.5 active:bg-accent"
                  >
                    <Plus size={12} color={colores.primerPlano} />
                  </Pressable>
                </Pressable>
                <Pressable
                  accessibilityRole="button"
                  accessibilityLabel={`Añadir ${producto.nombre} a la solicitud`}
                  onPress={(e) => {
                    e.stopPropagation();
                    anadirAlPedido();
                  }}
                  className="flex-1 items-center rounded-lg bg-primary py-1.5 active:opacity-90"
                >
                  <Text className="text-xs font-semibold text-primary-foreground">Añadir</Text>
                </Pressable>
              </View>
            )}
          </View>
        </Card>
      </Pressable>
    );
  }

  // Variante 1 (clasica): diseño compacto original de 2 columnas.
  return (
    <Pressable onPress={abrirDetalle} className="max-w-[50%] flex-1 active:opacity-80">
      <Card className="flex-1 justify-between gap-0 overflow-hidden rounded-lg border border-border bg-background p-0 shadow-sm">
        {/* Bloque de cabecera: imagen con insignias + nombre */}
        <View>
          <View className="relative aspect-square w-full overflow-hidden bg-muted">
            <View className="h-full w-full p-2.5">
              <Image
                source={fuenteImagen(producto.imagen_url)}
                className="h-full w-full"
                contentFit="cover"
                transition={200}
              />
            </View>
            {producto.etiqueta_energetica && (
              <View className="absolute right-2 top-2 rounded bg-emerald-600 px-1.5 py-0.5">
                <Text className="text-[10px] font-bold text-white">
                  {producto.etiqueta_energetica}
                </Text>
              </View>
            )}
            {producto.descuento_pct > 0 && (
              <View className="absolute left-2 top-2 rounded bg-primary px-1.5 py-0.5">
                <Text className="text-[10px] font-bold text-primary-foreground">
                  -{formatPct(producto.descuento_pct)}
                </Text>
              </View>
            )}
          </View>
          <View className="p-2.5">
            <Text numberOfLines={2} className="text-[13px] font-semibold leading-tight">
              {producto.nombre}
            </Text>
          </View>
        </View>

        {/* Divisor */}
        <View className="h-px bg-border" />

        {/* Bloque central: referencia + precio y stepper */}
        <View className="gap-1.5 p-2.5">
          {/* Referencia en su propia fila (no se corta en tarjetas estrechas) */}
          <Text numberOfLines={1} className="text-xs text-muted-foreground">
            Ref: {producto.referencia}
          </Text>

          {/* Proveedor (oculto en modo 1-proveedor para evitar redundancia) */}
          {mostrarProveedor && producto.proveedor_nombre && (
            <Text numberOfLines={1} className="text-[10px] text-muted-foreground">
              {producto.proveedor_nombre}
            </Text>
          )}

          {/* Fila de precio con unidad de venta y estado fiscal */}
          <View className="flex-row flex-wrap items-baseline gap-x-1.5">
            <Text className="text-sm font-bold">
              {formatEUR(producto.precio_final)}
              {unidad !== 'ud' ? ` / ${unidad}` : ''}
            </Text>
            {producto.descuento_pct > 0 && (
              <Text className="text-[11px] text-muted-foreground line-through">
                {formatEUR(producto.precio_base)}
              </Text>
            )}
            <Text className="text-[10px] font-medium text-muted-foreground">Sin IVA</Text>
          </View>

          {minimo > 1 && (
            <Text numberOfLines={1} className="text-[11px] font-medium text-muted-foreground">
              Mín. {minimo} {unidad}
            </Text>
          )}

          {/* Stepper de cantidad (cantidad que se añadirá); no para admin ni solo_catalogo.
              Envuelto en un Pressable que corta la propagación para que el
              toque en −/+ no abra el detalle del producto. */}
          {session && permitePedir && (
            <View className="mt-1 flex-row items-center gap-1.5">
              <Pressable onPress={(e) => e.stopPropagation()}>
                <StepperCantidad
                  valor={cantidad}
                  min={minimo}
                  onCambiar={(n) => setCantidad(Math.min(CANTIDAD_MAX, Math.max(minimo, n)))}
                />
              </Pressable>
              {unidad !== 'ud' && (
                <Text numberOfLines={1} className="flex-shrink text-[11px] text-muted-foreground">
                  {unidad}
                </Text>
              )}
            </View>
          )}
        </View>

        {/* Botón "Añadir" a ancho completo (solo con sesión; no para admin ni solo_catalogo) */}
        {session && permitePedir && (
          <Pressable
            accessibilityRole="button"
            accessibilityLabel={`Añadir ${producto.nombre} al pedido`}
            onPress={(e) => {
              e.stopPropagation();
              anadirAlPedido();
            }}
            className="m-2.5 mt-0 items-center rounded-lg bg-primary py-2 active:opacity-90"
          >
            <Text className="text-xs font-medium text-primary-foreground">Añadir</Text>
          </Pressable>
        )}
      </Card>
    </Pressable>
  );
}

export default React.memo(TarjetaProducto);
