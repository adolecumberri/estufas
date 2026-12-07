import { Image } from 'expo-image';
import { router } from 'expo-router';
import { ShoppingCart, X } from 'lucide-react-native';
import * as React from 'react';
import {
  ScrollView,
  View,
  type NativeScrollEvent,
  type NativeSyntheticEvent,
  type StyleProp,
  type ViewStyle,
} from 'react-native';
import { useSafeAreaInsets } from 'react-native-safe-area-context';

import { Screen, ScreenScroll } from '@/shared/componentes/screen';
import { ScreenHeader } from '@/shared/componentes/screen-header';
import { ORIGENES_DESCUENTO } from '@/shared/constantes';
import { formatEUR, formatPct, formatUnidad } from '@/shared/lib/format';
import { esVarianteProductoEditorial } from '@/shared/lib/settings';
import type { ProductoDetalle, ValorCaracteristica } from '@/shared/lib/types';
import { Badge } from '@/shared/ui/badge';
import { Button } from '@/shared/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/shared/ui/card';
import { IconButton } from '@/shared/ui/icon-button';
import { Separator } from '@/shared/ui/separator';
import { StepperCantidad } from '@/shared/ui/stepper';
import { Text } from '@/shared/ui/text';
import { fuenteImagen } from '@/features/catalogo/lib/imagenes';

// Formatea un valor flexible de la ficha técnica (JSONB productos.datos).
function formatearValorDato(
  valor: string | number | boolean | null,
  unidad: string | null
): string {
  if (valor === null) return '—';
  if (typeof valor === 'boolean') return valor ? 'Sí' : 'No';
  const base = String(valor);
  return unidad ? `${base} ${unidad}` : base;
}

export interface PropsProductoDetalleVista {
  producto: ProductoDetalle;
  origen: string;
  session: boolean;
  esAdmin: boolean;
  esSoloCatalogo: boolean;
  esUnicoProveedor: boolean;
  clienteObjetivoId: string | null;
  aviso: string | null;
  limpiarAviso: () => void;
  cantidad: number;
  setCantidad: (n: number) => void;
  onAnadir: () => void;
  estiloTema: StyleProp<ViewStyle>;
}

function SeccionesTecnicas({
  producto,
  grupos,
}: {
  producto: ProductoDetalle;
  grupos: [string, ValorCaracteristica[]][];
}) {
  const preciosTransporte = producto.precios_transporte;
  const filasTransporte = preciosTransporte && [
    { etiqueta: 'Camión', valor: preciosTransporte.camion },
    { etiqueta: 'Palet', valor: preciosTransporte.palet },
    { etiqueta: 'Franquicia', valor: preciosTransporte.franquicia },
  ];

  return (
    <>
      {filasTransporte && filasTransporte.some((f) => f.valor !== null) && (
        <Card>
          <CardHeader>
            <CardTitle className="text-base">Precios por transporte</CardTitle>
          </CardHeader>
          <CardContent className="gap-0">
            {filasTransporte.map((f, i) => (
              <React.Fragment key={f.etiqueta}>
                {i > 0 && <Separator className="my-2" />}
                <View className="flex-row items-center justify-between">
                  <Text className="text-sm text-muted-foreground">{f.etiqueta}</Text>
                  <Text className="text-sm font-medium">
                    {f.valor !== null ? formatEUR(f.valor) : '—'}
                  </Text>
                </View>
              </React.Fragment>
            ))}
            <Text className="mt-2 text-xs text-muted-foreground">
              Según el tipo de transporte del pedido.
            </Text>
          </CardContent>
        </Card>
      )}

      {producto.datos?.length
        ? producto.datos.map((g) => (
            <Card key={g.grupo}>
              <CardHeader>
                <CardTitle className="text-base">{g.grupo}</CardTitle>
              </CardHeader>
              <CardContent className="gap-0">
                {g.filas.map((f, i) => (
                  <React.Fragment key={f.clave}>
                    {i > 0 && <Separator className="my-2" />}
                    <View className="flex-row items-center justify-between gap-3">
                      <Text className="flex-1 text-sm text-muted-foreground">{f.nombre}</Text>
                      <Text className="text-right text-sm font-medium">
                        {formatearValorDato(f.valor, f.unidad)}
                      </Text>
                    </View>
                  </React.Fragment>
                ))}
              </CardContent>
            </Card>
          ))
        : grupos.map(([grupo, caracteristicas]) => (
            <Card key={grupo}>
              <CardHeader>
                <CardTitle className="text-base">{grupo}</CardTitle>
              </CardHeader>
              <CardContent className="gap-0">
                {caracteristicas.map((c, i) => (
                  <React.Fragment key={c.clave}>
                    {i > 0 && <Separator className="my-2" />}
                    <View className="flex-row items-center justify-between gap-3">
                      <Text className="flex-1 text-sm text-muted-foreground">{c.nombre}</Text>
                      <Text className="text-right text-sm font-medium">
                        {typeof c.valor === 'boolean' ? (c.valor ? 'Sí' : 'No') : c.valor}
                        {typeof c.valor !== 'boolean' && c.unidad ? ` ${c.unidad}` : ''}
                      </Text>
                    </View>
                  </React.Fragment>
                ))}
              </CardContent>
            </Card>
          ))}

      {producto.descripcion && (
        <Card>
          <CardHeader>
            <CardTitle className="text-base">Descripción</CardTitle>
          </CardHeader>
          <CardContent>
            <Text className="leading-relaxed text-foreground">{producto.descripcion}</Text>
          </CardContent>
        </Card>
      )}
    </>
  );
}

// Vista de detalle de producto con 2 variantes conmutables desde `settings.env`:
//   - clasica   (v1): layout vertical clásico.
//   - editorial (v2): escaparate visual con contador de galería, tarjeta de tarifa
//                     destacada y barra inferior fija para añadir con subtotal vivo.
export function ProductoDetalleVista(props: PropsProductoDetalleVista) {
  const {
    producto,
    origen,
    session,
    esAdmin,
    esSoloCatalogo,
    esUnicoProveedor,
    clienteObjetivoId,
    aviso,
    limpiarAviso,
    cantidad,
    setCantidad,
    onAnadir,
    estiloTema,
  } = props;

  const insets = useSafeAreaInsets();
  const [indiceFoto, setIndiceFoto] = React.useState(0);
  const [anchoGaleria, setAnchoGaleria] = React.useState(0);

  const minimo = Math.max(1, producto.cantidad_minima ?? 1);
  const unidad = formatUnidad(producto.unidad_etiqueta);
  const mostrarCarrito = session && !esAdmin && !esSoloCatalogo;
  const permitePedir = !esAdmin && !esSoloCatalogo;

  const grupos = React.useMemo(() => {
    const mapa = new Map<string, typeof producto.caracteristicas>();
    for (const c of producto.caracteristicas) {
      const lista = mapa.get(c.grupo) ?? [];
      lista.push(c);
      mapa.set(c.grupo, lista);
    }
    return Array.from(mapa.entries());
  }, [producto]);

  const imagenes = [producto.imagen_url, ...producto.galeria.map((g) => g.url)].filter(
    (u): u is string => Boolean(u)
  );
  const fuentes = imagenes.length > 0 ? imagenes : [null];

  const manejarScrollGaleria = (e: NativeSyntheticEvent<NativeScrollEvent>) => {
    const ancho = anchoGaleria || e.nativeEvent.layoutMeasurement.width;
    if (ancho <= 0) return;
    const idx = Math.round(e.nativeEvent.contentOffset.x / ancho);
    setIndiceFoto(Math.max(0, Math.min(fuentes.length - 1, idx)));
  };

  if (esVarianteProductoEditorial) {
    const eyebrow = [producto.marca, producto.tipo, `Ref. ${producto.referencia}`]
      .filter(Boolean)
      .join(' · ');

    return (
      <Screen className="flex-1" style={estiloTema}>
        <View className="px-2 pt-1">
          <ScreenHeader
            titulo={producto.nombre}
            subtitulo={origen}
            respaldo="/"
            accion={
              mostrarCarrito ? (
                <IconButton
                  icono={ShoppingCart}
                  tamano={20}
                  etiquetaAccesibilidad="Ver solicitud"
                  onPress={() => router.push('/solicitud')}
                />
              ) : undefined
            }
          />
        </View>

        <ScrollView
          showsVerticalScrollIndicator={false}
          className="flex-1"
          contentContainerStyle={{
            paddingBottom: (permitePedir ? 104 : 32) + insets.bottom,
          }}
        >
          {!esSoloCatalogo && aviso && (
            <View className="mx-4 mt-2 flex-row items-start gap-2 rounded-lg border border-primary/40 bg-primary/10 p-3">
              <Text className="flex-1 text-sm">{aviso}</Text>
              <IconButton
                icono={X}
                tamano={16}
                etiquetaAccesibilidad="Cerrar aviso"
                onPress={limpiarAviso}
              />
            </View>
          )}

          {/* Galería editorial con contador de fotos */}
          <View
            className="relative bg-muted"
            onLayout={(e) => setAnchoGaleria(e.nativeEvent.layout.width)}
          >
            <ScrollView
              horizontal
              pagingEnabled
              showsVerticalScrollIndicator={false}
              showsHorizontalScrollIndicator={false}
              onMomentumScrollEnd={manejarScrollGaleria}
            >
              {fuentes.map((url, i) => (
                <Image
                  key={`${url}-${i}`}
                  source={fuenteImagen(url)}
                  className="h-80 w-screen bg-muted web:max-w-[430px]"
                  style={anchoGaleria > 0 ? { width: anchoGaleria } : undefined}
                  contentFit="cover"
                  transition={200}
                />
              ))}
            </ScrollView>
            {fuentes.length > 1 && (
              <View className="absolute bottom-3 right-3 rounded-full bg-background/90 px-2.5 py-1">
                <Text className="text-xs font-medium text-foreground">
                  {indiceFoto + 1} / {fuentes.length}
                </Text>
              </View>
            )}
          </View>

          <View className="gap-4 p-4">
            {/* Identidad editorial del producto */}
            <View className="gap-1.5">
              <Text className="text-xs font-medium uppercase tracking-wider text-muted-foreground">
                {eyebrow}
              </Text>
              <Text className="text-2xl font-bold tracking-tight text-foreground">
                {producto.nombre}
              </Text>
              {!esUnicoProveedor && producto.proveedor_nombre && (
                <Text className="text-xs text-muted-foreground">
                  Proveedor: {producto.proveedor_nombre}
                </Text>
              )}
              {(producto.categorias.length > 0 || producto.etiqueta_energetica) && (
                <View className="mt-1 flex-row flex-wrap gap-1.5">
                  {producto.categorias.map((c) => (
                    <Badge key={c} variant="secondary">
                      <Text>{c}</Text>
                    </Badge>
                  ))}
                  {producto.etiqueta_energetica && (
                    <Badge className="bg-emerald-600">
                      <Text className="text-white">Energía {producto.etiqueta_energetica}</Text>
                    </Badge>
                  )}
                </View>
              )}
            </View>

            {/* Tarjeta destacada de tarifa y formato de venta */}
            <Card className="gap-0 border-primary/25 bg-primary/5 py-4">
              <CardContent className="gap-2">
                <View className="flex-row flex-wrap items-baseline gap-2">
                  <Text className="text-3xl font-bold text-foreground">
                    {formatEUR(producto.precio_final)}
                  </Text>
                  {unidad !== 'ud' && (
                    <Text className="text-base font-medium text-muted-foreground">/ {unidad}</Text>
                  )}
                  {producto.descuento_pct > 0 && (
                    <Text className="text-sm text-muted-foreground line-through">
                      {formatEUR(producto.precio_base)}
                    </Text>
                  )}
                </View>

                <View className="flex-row flex-wrap items-center gap-1.5">
                  {producto.descuento_pct > 0 && (
                    <Badge>
                      <Text>
                        -{formatPct(producto.descuento_pct)} ·{' '}
                        {ORIGENES_DESCUENTO[producto.descuento_origen]?.etiqueta ?? 'Descuento'}
                      </Text>
                    </Badge>
                  )}
                  {minimo > 1 && (
                    <Badge variant="outline" className="bg-background">
                      <Text>
                        Pedido mínimo: {minimo} {unidad}
                      </Text>
                    </Badge>
                  )}
                  {minimo === 1 && unidad !== 'ud' && (
                    <Badge variant="outline" className="bg-background">
                      <Text>Unidad: {unidad}</Text>
                    </Badge>
                  )}
                </View>

                <Text className="text-xs text-muted-foreground">
                  Precios netos B2B sin impuestos.
                </Text>
              </CardContent>
            </Card>

            {session && esAdmin && (
              <Text className="text-xs text-muted-foreground">
                Vista de administración: solo lectura
              </Text>
            )}

            <SeccionesTecnicas producto={producto} grupos={grupos} />

            {!esSoloCatalogo && clienteObjetivoId && (
              <Text className="text-center text-xs text-muted-foreground">
                Estás preparando una solicitud para un cliente asignado: las tarifas mostradas son
                las suyas.
              </Text>
            )}
          </View>
        </ScrollView>

        {/* Barra inferior fija de acción (oculta por completo en modo escaparate) */}
        {permitePedir && (
          <View
            className="border-t border-border bg-background px-4 pt-3"
            style={{ paddingBottom: Math.max(12, insets.bottom) }}
          >
            {session ? (
              <View className="flex-row items-center gap-3">
                <StepperCantidad
                  valor={cantidad}
                  min={minimo}
                  onCambiar={(n) => setCantidad(Math.min(999, Math.max(minimo, n)))}
                />
                <Button className="flex-1" onPress={onAnadir}>
                  <Text>Añadir · {formatEUR(producto.precio_final * cantidad)}</Text>
                </Button>
              </View>
            ) : (
              <Button variant="outline" className="w-full" onPress={() => router.push('/acceso')}>
                <Text>Inicia sesión para solicitar</Text>
              </Button>
            )}
          </View>
        )}
      </Screen>
    );
  }

  // Variante 1 (clasica): diseño vertical original.
  return (
    <ScreenScroll contentClassName="gap-0 p-0" style={estiloTema}>
      {/* 1. Cabecera: título del producto + origen + acceso al carrito */}
      <View className="px-2">
        <ScreenHeader
          titulo={producto.nombre}
          subtitulo={origen}
          respaldo="/"
          accion={
            mostrarCarrito ? (
              <IconButton
                icono={ShoppingCart}
                tamano={20}
                etiquetaAccesibilidad="Ver solicitud"
                onPress={() => router.push('/solicitud')}
              />
            ) : undefined
          }
        />
      </View>

      {/* Aviso global del carrito (p. ej. no mezclar proveedores) */}
      {!esSoloCatalogo && aviso && (
        <View className="mx-4 mt-2 flex-row items-start gap-2 rounded-lg border border-primary/40 bg-primary/10 p-3">
          <Text className="flex-1 text-sm">{aviso}</Text>
          <IconButton
            icono={X}
            tamano={16}
            etiquetaAccesibilidad="Cerrar aviso"
            onPress={limpiarAviso}
          />
        </View>
      )}

      {/* 2. Galería de imágenes */}
      <ScrollView
        horizontal
        pagingEnabled
        showsVerticalScrollIndicator={false}
        showsHorizontalScrollIndicator={false}
      >
        {fuentes.map((url, i) => (
          <Image
            key={`${url}-${i}`}
            source={fuenteImagen(url)}
            className="h-80 w-screen bg-muted web:max-w-[430px]"
            contentFit="cover"
            transition={200}
          />
        ))}
      </ScrollView>

      {/* 3. Referencia y marca · tipo */}
      <View className="mt-2 gap-0.5 px-4">
        <Text className="text-sm text-muted-foreground">Ref: {producto.referencia}</Text>
        {!esUnicoProveedor && producto.proveedor_nombre && (
          <Text className="text-xs text-muted-foreground">
            Proveedor: {producto.proveedor_nombre}
          </Text>
        )}
        {(producto.marca || producto.tipo) && (
          <Text className="text-sm text-muted-foreground">
            {[producto.marca, producto.tipo].filter(Boolean).join(' · ')}
          </Text>
        )}
      </View>

      {/* 4. Chips de categoría + etiqueta energética */}
      <View className="mt-2 flex-row flex-wrap gap-1.5 px-4">
        {producto.categorias.map((c) => (
          <Badge key={c} variant="secondary">
            <Text>{c}</Text>
          </Badge>
        ))}
        {producto.etiqueta_energetica && (
          <Badge className="bg-emerald-600">
            <Text className="text-white">Energía {producto.etiqueta_energetica}</Text>
          </Badge>
        )}
      </View>

      {/* 5. Cantidad y añadir (oculto por completo en modo escaparate) */}
      {!esSoloCatalogo && (
        <View className="mt-4 gap-2 px-4">
          {session && esAdmin ? (
            <Text className="text-sm text-muted-foreground">
              Vista de administración: solo lectura
            </Text>
          ) : session ? (
            <>
              <View className="flex-row items-center gap-3">
                <StepperCantidad
                  valor={cantidad}
                  min={minimo}
                  onCambiar={(n) => setCantidad(Math.min(999, Math.max(minimo, n)))}
                />
                <Button className="flex-1" onPress={onAnadir}>
                  <Text>Añadir a la solicitud</Text>
                </Button>
              </View>
              {(minimo > 1 || unidad !== 'ud') && (
                <Text className="text-xs text-muted-foreground">
                  {minimo > 1 ? `Pedido mínimo: ${minimo} ${unidad}` : `Unidad de venta: ${unidad}`}
                </Text>
              )}
            </>
          ) : (
            <Button variant="outline" onPress={() => router.push('/acceso')}>
              <Text>Inicia sesión para añadir</Text>
            </Button>
          )}
        </View>
      )}

      {/* 6. Precio + características + descripción + aviso de cliente */}
      <View className="gap-4 p-4">
        <Card>
          <CardContent className="gap-1">
            <View className="flex-row flex-wrap items-baseline gap-2">
              <Text className="text-2xl font-bold">
                {formatEUR(producto.precio_final)}
                {unidad !== 'ud' ? ` / ${unidad}` : ''}
              </Text>
              {producto.descuento_pct > 0 && (
                <Text className="text-sm text-muted-foreground line-through">
                  {formatEUR(producto.precio_base)}
                </Text>
              )}
            </View>
            {minimo > 1 && (
              <Badge variant="outline" className="self-start">
                <Text>
                  Mín. {minimo} {unidad}
                </Text>
              </Badge>
            )}
            {producto.descuento_pct > 0 && (
              <Badge variant="secondary" className="self-start">
                <Text>
                  {ORIGENES_DESCUENTO[producto.descuento_origen]?.etiqueta ?? 'Descuento'} ·{' '}
                  {formatPct(producto.descuento_pct)}
                </Text>
              </Badge>
            )}
            <Text className="text-xs text-muted-foreground">
              Los precios no incluyen impuestos.
            </Text>
          </CardContent>
        </Card>

        <SeccionesTecnicas producto={producto} grupos={grupos} />

        {!esSoloCatalogo && clienteObjetivoId && (
          <Text className="text-center text-xs text-muted-foreground">
            Estás añadiendo productos para un cliente asignado: los precios mostrados son los suyos.
          </Text>
        )}
      </View>
    </ScreenScroll>
  );
}
