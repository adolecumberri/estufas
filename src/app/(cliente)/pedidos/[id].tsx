import { Image } from 'expo-image';
import { router, useLocalSearchParams } from 'expo-router';
import {
  BadgeCheck,
  Banknote,
  Building2,
  CalendarDays,
  CheckCircle2,
  History,
  SlidersHorizontal,
  UserRound,
  XCircle,
} from 'lucide-react-native';
import * as React from 'react';
import { ScrollView, View } from 'react-native';

import { EmptyState, ErrorView, LoadingView } from '@/shared/componentes/estados';
import { FilaDetalle } from '@/shared/componentes/list-card';
import { Screen, ScreenScroll } from '@/shared/componentes/screen';
import { ScreenHeader } from '@/shared/componentes/screen-header';
import { Badge } from '@/shared/ui/badge';
import { Button } from '@/shared/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/shared/ui/card';
import { ConfirmDialog } from '@/shared/ui/confirm-dialog';
import { Input } from '@/shared/ui/input';
import { Separator } from '@/shared/ui/separator';
import { Text } from '@/shared/ui/text';
import {
  ESTADOS_PEDIDO,
  ORIGENES_DESCUENTO,
  ROLES,
  TIPOS_CLIENTE,
  type EstadoPedido,
} from '@/shared/constantes';
import { useCatalogo } from '@/features/catalogo/hooks/use-catalogo';
import { useAccionesPedido, usePedido } from '@/features/pedidos/hooks/use-pedidos';
import { obtenerProducto } from '@/features/catalogo/lib/catalogo-local';
import { usePermisos } from '@/shared/seguridad/use-permisos';
import { formatEUR, formatFecha, formatFechaHora, formatUnidad } from '@/shared/lib/format';
import { fuenteImagen } from '@/features/catalogo/lib/imagenes';
import { useColoresIcono } from '@/shared/lib/theme';

export default function PedidoDetalle() {
  const { id, desde } = useLocalSearchParams<{ id: string; desde?: string }>();
  const { puede } = usePermisos();
  const { detalle, cargando, error, recargar } = usePedido(id);
  const { cancelar, confirmar, avanzar, ajustarDescuento } = useAccionesPedido();
  const catalogo = useCatalogo();
  const colores = useColoresIcono();

  const [lineaAjuste, setLineaAjuste] = React.useState<string | null>(null);
  const [pctAjuste, setPctAjuste] = React.useState('');
  const [mensaje, setMensaje] = React.useState<string | null>(null);
  const [trabajando, setTrabajando] = React.useState(false);

  // Confirmación previa a cualquier cambio de estado (feedback 10/11/2026):
  // la acción real se ejecuta solo al confirmar el diálogo.
  type AccionDetalle = 'cancelar_cliente' | 'confirmar' | 'preparacion' | 'completado' | 'cancelar';
  const [dialogo, setDialogo] = React.useState<AccionDetalle | null>(null);

  // Acciones por capacidad (decisión 10/11/2026): el comercial y el admin
  // operan pedidos de clientes (pedidos:confirmar); el bloque del cliente
  // propietario (editar/cancelar su solicitud) usa pedidos:crear_propio, que
  // el admin NO tiene por la excepción acordada.
  const puedeGestionar = puede('pedidos:confirmar');
  const puedeComoCliente = puede('pedidos:crear_propio');

  const varianteEstado = (estado: EstadoPedido) => {
    switch (estado) {
      case 'solicitado':
        return 'secondary' as const;
      case 'confirmado':
        return 'default' as const;
      case 'en_preparacion':
        return 'outline' as const;
      case 'completado':
        return 'secondary' as const;
      case 'cancelado':
        return 'destructive' as const;
    }
  };

  const ejecutar = async (fn: () => Promise<{ error: string | null }>, ok: string) => {
    setTrabajando(true);
    setMensaje(null);
    const { error } = await fn();
    setTrabajando(false);
    if (error) {
      setMensaje(error);
      return;
    }
    setMensaje(ok);
    await recargar();
  };

  // Ficha local de cada producto del pedido (imagen, tipo y marca para las
  // miniaturas y las líneas). Consulta directa al SQLite local; si la
  // plataforma no lo soporta o el producto no está, se intenta con el
  // catálogo paginado del hook y, si no, se usará el placeholder empaquetado.
  const fichasLinea = React.useMemo(() => {
    const mapa = new Map<
      string,
      {
        imagen_url: string | null;
        tipo: string | null;
        marca: string | null;
        unidad_etiqueta: string;
      }
    >();
    if (!detalle) return mapa;
    for (const l of detalle.lineas) {
      if (mapa.has(l.producto_id)) continue;
      try {
        const fila = obtenerProducto(l.producto_id);
        if (fila) {
          mapa.set(l.producto_id, {
            imagen_url: fila.imagen_url,
            tipo: fila.tipo,
            marca: fila.marca_nombre,
            unidad_etiqueta: formatUnidad(fila.unidad_etiqueta),
          });
          continue;
        }
      } catch {
        // SQLite no disponible (p. ej. web): fallback al catálogo del hook.
      }
      const p = catalogo.productos.find((c) => c.producto_id === l.producto_id);
      mapa.set(
        l.producto_id,
        p
          ? {
              imagen_url: p.imagen_url,
              tipo: p.tipo,
              marca: p.marca,
              unidad_etiqueta: formatUnidad(p.unidad_etiqueta),
            }
          : { imagen_url: null, tipo: null, marca: null, unidad_etiqueta: 'ud' }
      );
    }
    return mapa;
  }, [detalle, catalogo.productos]);

  if (cargando) {
    return (
      <Screen>
        <LoadingView texto="Cargando pedido…" />
      </Screen>
    );
  }

  if (error) {
    return (
      <Screen>
        <ErrorView mensaje={error} onReintentar={() => void recargar()} />
      </Screen>
    );
  }

  if (!detalle) {
    return (
      <Screen>
        <EmptyState
          titulo="Pedido no disponible"
          descripcion="No se ha podido cargar este pedido."
        />
      </Screen>
    );
  }

  const { pedido, lineas, historial } = detalle;
  const total = lineas.reduce((acc, l) => acc + l.total_linea, 0);

  // Datos del diálogo de confirmación: texto con el pedido (nº/cliente) y la
  // acción concreta a ejecutar tras confirmar.
  const nombreClientePedido = pedido.cliente
    ? (pedido.cliente.razon_social ??
      `${pedido.cliente.nombre} ${pedido.cliente.apellidos ?? ''}`.trim())
    : null;
  const destinoPedido = `el pedido nº ${pedido.numero_pedido}${
    nombreClientePedido ? ` de ${nombreClientePedido}` : ''
  }`;
  const datosDialogo =
    dialogo === null
      ? null
      : {
          cancelar_cliente: {
            titulo: 'Cancelar solicitud',
            mensaje: `¿Cancelar tu solicitud nº ${pedido.numero_pedido}? No podrás recuperarla.`,
            texto: 'Cancelar solicitud',
            destructivo: true,
            fn: () => cancelar(pedido.id, 'Cancelado por el cliente'),
            ok: 'Pedido cancelado',
          },
          confirmar: {
            titulo: 'Confirmar pedido',
            mensaje: `¿Confirmar ${destinoPedido}? Pasará a confirmado y dejará de estar pendiente.`,
            texto: 'Confirmar pedido',
            destructivo: false,
            fn: () => confirmar(pedido.id, 'Pedido confirmado'),
            ok: 'Pedido confirmado',
          },
          preparacion: {
            titulo: 'Pasar a preparación',
            mensaje: `¿Marcar ${destinoPedido} como en preparación?`,
            texto: 'Marcar en preparación',
            destructivo: false,
            fn: () => avanzar(pedido.id, 'en_preparacion', 'Pasa a preparación'),
            ok: 'Pedido en preparación',
          },
          completado: {
            titulo: 'Marcar completado',
            mensaje: `¿Marcar ${destinoPedido} como completado? Esta acción cierra el pedido.`,
            texto: 'Marcar completado',
            destructivo: false,
            fn: () => avanzar(pedido.id, 'completado', 'Pedido completado'),
            ok: 'Pedido completado',
          },
          cancelar: {
            titulo: 'Cancelar pedido',
            mensaje: `¿Cancelar ${destinoPedido}? Esta acción no se puede deshacer.`,
            texto: 'Cancelar pedido',
            destructivo: true,
            fn: () => cancelar(pedido.id, 'Cancelado por comercial'),
            ok: 'Pedido cancelado',
          },
        }[dialogo];

  // El embed `pedido.proveedor` lo añade el worker backend (types.ts +
  // use-pedidos.ts). Cast seguro mientras el campo no esté en el tipo Pedido;
  // cuando llegue, basta con usar `pedido.proveedor?.nombre` directamente.
  const proveedorPedido = (pedido as typeof pedido & { proveedor?: { nombre: string } | null })
    .proveedor;

  return (
    <ScreenScroll>
      {/* 1. Cabecera: volver + Detalle de Gestión + nº + estado */}
      <ScreenHeader
        titulo={`Pedido nº ${pedido.numero_pedido}`}
        subtitulo="Detalle de Gestión"
        respaldo={desde ?? '/pedidos'}
        accion={
          <Badge variant={varianteEstado(pedido.estado)}>
            <Text>{ESTADOS_PEDIDO[pedido.estado].etiqueta}</Text>
          </Badge>
        }
      />

      {/* 2. Miniaturas de productos del pedido */}
      <ScrollView
        horizontal
        showsHorizontalScrollIndicator={false}
        contentContainerStyle={{ gap: 12 }}
        className="-mx-4 px-4"
      >
        {lineas.map((l) => {
          const ficha = fichasLinea.get(l.producto_id);
          const unidad = formatUnidad(ficha?.unidad_etiqueta);
          return (
            <View
              key={l.id}
              className="relative aspect-[4/3] w-44 overflow-hidden rounded-lg bg-muted"
            >
              <Image
                source={fuenteImagen(ficha?.imagen_url ?? null)}
                className="h-full w-full"
                contentFit="cover"
                transition={150}
              />
              <View className="absolute inset-x-2 bottom-2 flex-row items-center justify-between gap-2 rounded-lg bg-background/90 px-2 py-1.5">
                <Text numberOfLines={1} className="flex-1 text-xs font-semibold">
                  {l.nombre_producto}
                </Text>
                <Text className="text-xs font-bold text-primary">
                  {unidad === 'ud' ? `${l.cantidad}×` : `${l.cantidad} ${unidad}`}
                </Text>
              </View>
            </View>
          );
        })}
      </ScrollView>

      {/* 3. Fecha de registro + ID */}
      <Card className="rounded-lg">
        <CardContent className="gap-1">
          <View className="flex-row items-center justify-between gap-2">
            <View className="flex-row items-center gap-2">
              <CalendarDays size={16} color={colores.tenue} />
              <View>
                <Text className="text-xs text-muted-foreground">Fecha de registro</Text>
                <Text className="text-sm">{formatFecha(pedido.fecha_pedido)}</Text>
              </View>
            </View>
            <Text className="rounded-full bg-muted px-2 py-0.5 text-xs text-muted-foreground">
              ID: #ORD-{pedido.id.slice(0, 6).toUpperCase()}
            </Text>
          </View>
          {/* Atribución del creador (fn_pedido_detalle): quién registró el
                pedido — el cliente, su comercial o el admin. */}
          {pedido.creado_por_nombre ? (
            <View className="flex-row items-center justify-between gap-2">
              <Text className="text-xs text-muted-foreground">Creado por</Text>
              <Text className="text-sm">
                {pedido.creado_por_nombre}
                {pedido.creado_por_rol
                  ? ` (${
                      ROLES[pedido.creado_por_rol as keyof typeof ROLES]?.etiqueta ??
                      pedido.creado_por_rol
                    })`
                  : ''}
              </Text>
            </View>
          ) : null}
          {pedido.observaciones && (
            <>
              <Text className="mt-2 text-xs text-muted-foreground">Observaciones</Text>
              <Text className="text-sm">{pedido.observaciones}</Text>
            </>
          )}
          {/* El detalle trae proveedor_id; el NOMBRE llega con el embed
                pedido.proveedor (backend). Sin nombre se muestra el id. */}
          {puedeGestionar && pedido.proveedor_id && (
            <>
              <Text className="mt-2 text-xs text-muted-foreground">Proveedor</Text>
              <Text className="text-sm">{proveedorPedido?.nombre ?? pedido.proveedor_id}</Text>
            </>
          )}
        </CardContent>
      </Card>

      {/* 4. Cliente (visible para comercial/admin) */}
      {puedeGestionar && pedido.cliente && (
        <Card className="rounded-lg">
          <CardContent className="gap-2">
            <View className="flex-row items-center justify-between gap-2">
              <View className="flex-row items-center gap-1.5">
                <Building2 size={16} color={colores.tenue} />
                <Text className="text-xs uppercase tracking-wider text-muted-foreground">
                  Cliente
                </Text>
              </View>
              <Badge variant="outline" className="gap-1">
                <BadgeCheck size={12} color={colores.primario} />
                <Text>
                  {pedido.cliente.tipo_cliente
                    ? TIPOS_CLIENTE[pedido.cliente.tipo_cliente].etiqueta
                    : 'Cliente'}
                </Text>
              </Badge>
            </View>
            <Text className="text-base font-medium">
              {pedido.cliente.razon_social ??
                `${pedido.cliente.nombre} ${pedido.cliente.apellidos ?? ''}`.trim()}
            </Text>
            <Text className="text-sm text-muted-foreground">{pedido.cliente.email}</Text>
            {pedido.cliente.telefono && (
              <Text className="text-sm text-muted-foreground">{pedido.cliente.telefono}</Text>
            )}
            {pedido.cliente.nif_cif && (
              <Text className="self-start rounded-md bg-muted px-2 py-0.5 text-xs text-muted-foreground">
                CIF: {pedido.cliente.nif_cif}
              </Text>
            )}
            <Button
              size="sm"
              variant="outline"
              className="self-start"
              onPress={() => router.push(`/cartera/${pedido.cliente_id}`)}
            >
              <UserRound size={14} color={colores.tenue} />
              <Text className="text-xs">Ver ficha</Text>
            </Button>
          </CardContent>
        </Card>
      )}

      {/* 5. Líneas de Producto + resumen */}
      <Card className="rounded-lg p-3">
        <CardHeader className="px-3 pt-1">
          <View className="flex-row items-center justify-between gap-2">
            <CardTitle className="text-base">Líneas de Producto</CardTitle>
            <Text className="text-xs text-muted-foreground">
              {lineas.length} {lineas.length === 1 ? 'artículo' : 'artículos'}
            </Text>
          </View>
        </CardHeader>
        <CardContent className="gap-3 px-3">
          {lineas.map((l) => {
            const ficha = fichasLinea.get(l.producto_id);
            const unidad = formatUnidad(ficha?.unidad_etiqueta);
            const infoLinea = [ficha?.marca, ficha?.tipo].filter(Boolean).join(' · ');
            return (
              <View key={l.id} className="gap-1.5 rounded-lg bg-muted p-3">
                <View className="flex-row items-start justify-between gap-2">
                  <View className="flex-1 flex-row items-center gap-1.5">
                    <Text className="rounded bg-accent px-1.5 py-0.5 text-xs font-medium">
                      {unidad === 'ud' ? `${l.cantidad}×` : `${l.cantidad} ${unidad}`}
                    </Text>
                    <Text className="flex-1 text-sm font-medium">{l.nombre_producto}</Text>
                  </View>
                  <Text className="text-sm font-semibold">{formatEUR(l.total_linea)}</Text>
                </View>
                <Text className="text-xs text-muted-foreground">
                  Ref: {l.referencia_producto}
                  {infoLinea ? ` · ${infoLinea}` : ''}
                </Text>
                <View className="flex-row flex-wrap items-center gap-1.5">
                  {l.descuento_porcentaje > 0 ? (
                    <>
                      <Text className="text-xs text-muted-foreground line-through">
                        {formatEUR(l.precio_unitario)}/{unidad}
                      </Text>
                      <Text className="text-xs font-semibold">
                        {formatEUR(l.total_linea / l.cantidad)}/{unidad}
                      </Text>
                      <Badge variant="outline" className="border-primary/40 bg-primary/10">
                        <Text className="text-primary">
                          -{l.descuento_porcentaje}%{' '}
                          {ORIGENES_DESCUENTO[l.descuento_origen]?.etiqueta ?? 'Descuento'}
                        </Text>
                      </Badge>
                    </>
                  ) : (
                    <Text className="text-xs text-muted-foreground">
                      {formatEUR(l.precio_unitario)}/{unidad}
                    </Text>
                  )}
                </View>

                {puedeGestionar && pedido.estado === 'solicitado' && (
                  <View className="mt-1">
                    {lineaAjuste === l.id ? (
                      <View className="flex-row items-center gap-2">
                        <Input
                          keyboardType="decimal-pad"
                          value={pctAjuste}
                          onChangeText={setPctAjuste}
                          placeholder="%"
                          className="h-9 w-20 text-sm"
                        />
                        <Button
                          size="sm"
                          variant="secondary"
                          disabled={trabajando}
                          onPress={() =>
                            void ejecutar(async () => {
                              const pct = Number(pctAjuste.replace(',', '.'));
                              if (Number.isNaN(pct) || pct < 0 || pct > 100) {
                                return { error: 'Porcentaje inválido (0-100)' };
                              }
                              setLineaAjuste(null);
                              return ajustarDescuento(l.id, pct, `Ajuste a ${pct}%`);
                            }, 'Descuento actualizado')
                          }
                        >
                          <Text>Aplicar</Text>
                        </Button>
                        <Button size="sm" variant="ghost" onPress={() => setLineaAjuste(null)}>
                          <Text className="text-xs">Cancelar</Text>
                        </Button>
                      </View>
                    ) : (
                      <Button
                        size="sm"
                        variant="outline"
                        onPress={() => {
                          setLineaAjuste(l.id);
                          setPctAjuste(String(l.descuento_porcentaje));
                        }}
                      >
                        <SlidersHorizontal size={14} color={colores.tenue} />
                        <Text className="text-xs">Ajustar descuento</Text>
                      </Button>
                    )}
                  </View>
                )}
              </View>
            );
          })}

          <Separator />

          {/* Resumen B2B */}
          <View className="flex-row items-center justify-between">
            <Text className="text-sm text-muted-foreground">Suma de partidas</Text>
            <Text className="text-sm text-muted-foreground">{formatEUR(total)}</Text>
          </View>
          <View className="flex-row items-center justify-between">
            <Text className="text-sm text-muted-foreground">Gastos de portes</Text>
            <Text className="text-sm font-medium text-emerald-600">Bonificado {formatEUR(0)}</Text>
          </View>
          <View className="flex-row items-center justify-between rounded-lg bg-muted p-3">
            <View className="gap-0.5">
              <Text className="text-xs uppercase tracking-wider text-muted-foreground">
                Total (sin impuestos)
              </Text>
              <Text className="text-2xl font-bold">{formatEUR(total)}</Text>
            </View>
            <View className="h-10 w-10 items-center justify-center rounded-lg bg-primary/10">
              <Banknote size={20} color={colores.primario} />
            </View>
          </View>
          <Text className="text-center text-xs text-muted-foreground">
            Precios netos B2B sin IVA según condiciones comerciales vigentes de distribución.
          </Text>
        </CardContent>
      </Card>

      {/* 6. Acciones por rol y estado (todas con confirmación previa) */}
      <View className="gap-2">
        {puedeComoCliente && pedido.estado === 'solicitado' && (
          <>
            <Button onPress={() => router.push(`/solicitud?editar=${pedido.id}`)}>
              <Text>Editar solicitud</Text>
            </Button>
            <Button
              variant="outline"
              className="border-destructive"
              disabled={trabajando}
              onPress={() => setDialogo('cancelar_cliente')}
            >
              <XCircle size={18} color={colores.destructivo} />
              <Text className="text-destructive">Cancelar solicitud</Text>
            </Button>
          </>
        )}
        {puedeGestionar && pedido.estado === 'solicitado' && (
          <>
            <Button disabled={trabajando} onPress={() => setDialogo('confirmar')}>
              <CheckCircle2 size={18} color={colores.primarioClaro} />
              <Text>Confirmar pedido</Text>
            </Button>
            <Button
              variant="outline"
              className="border-destructive"
              disabled={trabajando}
              onPress={() => setDialogo('cancelar')}
            >
              <XCircle size={18} color={colores.destructivo} />
              <Text className="text-destructive">Cancelar pedido</Text>
            </Button>
          </>
        )}
        {puedeGestionar && pedido.estado === 'confirmado' && (
          <>
            <Button disabled={trabajando} onPress={() => setDialogo('preparacion')}>
              <Text>Marcar en preparación</Text>
            </Button>
            <Button
              variant="outline"
              className="border-destructive"
              disabled={trabajando}
              onPress={() => setDialogo('cancelar')}
            >
              <XCircle size={18} color={colores.destructivo} />
              <Text className="text-destructive">Cancelar pedido</Text>
            </Button>
          </>
        )}
        {puedeGestionar && pedido.estado === 'en_preparacion' && (
          <Button disabled={trabajando} onPress={() => setDialogo('completado')}>
            <Text>Marcar completado</Text>
          </Button>
        )}
        {mensaje && <Text className="text-sm text-muted-foreground">{mensaje}</Text>}
      </View>

      {/* 7. Historial de estados */}
      <Card className="rounded-lg">
        <CardHeader>
          <View className="flex-row items-center justify-between gap-2">
            <View className="flex-row items-center gap-2">
              <History size={16} color={colores.tenue} />
              <CardTitle className="text-base">Historial de estados</CardTitle>
            </View>
            <Text className="text-xs text-muted-foreground">Registro auditable</Text>
          </View>
        </CardHeader>
        <CardContent className="gap-2">
          {historial.map((h) => (
            <View key={h.id} className="flex-row items-start justify-between gap-2">
              <View className="flex-1">
                <Text className="text-sm">
                  {h.estado_anterior ? (
                    <>
                      {ESTADOS_PEDIDO[h.estado_anterior].etiqueta} →{' '}
                      <Text className="font-medium">{ESTADOS_PEDIDO[h.estado_nuevo].etiqueta}</Text>
                    </>
                  ) : (
                    <Text className="font-medium">
                      Creado ({ESTADOS_PEDIDO[h.estado_nuevo].etiqueta})
                    </Text>
                  )}
                </Text>
                {h.nota && <Text className="text-xs text-muted-foreground">{h.nota}</Text>}
                {/* Atribución del actor (0028): quién hizo el cambio, incluido
                    el rol — decisión 10/11/2026: el admin también opera. */}
                {h.actor_nombre ? (
                  <FilaDetalle
                    etiqueta="Por"
                    valor={`${h.actor_nombre}${
                      h.actor_rol
                        ? ` (${ROLES[h.actor_rol as keyof typeof ROLES]?.etiqueta ?? h.actor_rol})`
                        : ''
                    }`}
                  />
                ) : null}
              </View>
              <Text className="text-xs text-muted-foreground">
                {formatFechaHora(h.fecha_cambio)}
              </Text>
            </View>
          ))}
        </CardContent>
      </Card>

      {/* Confirmación previa a cambios de estado (feedback 10/11/2026) */}
      <ConfirmDialog
        visible={datosDialogo !== null}
        titulo={datosDialogo?.titulo ?? ''}
        mensaje={datosDialogo?.mensaje ?? ''}
        textoConfirmar={datosDialogo?.texto ?? 'Confirmar'}
        destructivo={datosDialogo?.destructivo}
        onConfirmar={() => {
          if (!datosDialogo) return;
          const { fn, ok } = datosDialogo;
          setDialogo(null);
          void ejecutar(fn, ok);
        }}
        onCancelar={() => setDialogo(null)}
      />
    </ScreenScroll>
  );
}
