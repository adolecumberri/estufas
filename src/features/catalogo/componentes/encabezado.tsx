import { router } from 'expo-router';
import { LogIn, Menu, ShoppingCart } from 'lucide-react-native';
import * as React from 'react';
import { Pressable, View } from 'react-native';

import { IconButton } from '@/shared/ui/icon-button';
import { Text } from '@/shared/ui/text';
import { RUTAS } from '@/shared/constantes';
import { AccionCuenta } from '@/shared/componentes/accion-cuenta';
import { MarcaApp } from '@/shared/componentes/marca-app';
import { useSolicitud } from '@/features/carrito/contexto';
import { useClienteObjetivoNombre } from '@/features/carrito/use-cliente-objetivo';
import { useAuth } from '@/features/auth/use-auth';
import { useProveedorActivo } from '@/features/catalogo/proveedor-activo-contexto';
import { useColoresIcono } from '@/shared/lib/theme';
import type { Proveedor } from '@/shared/lib/types';

// Cabecera fija del catálogo (diseño Stitch): identidad del proveedor (en modo
// 1-proveedor o con `logo_url`) + acceso al carrito y a la cuenta. En modo
// escaparate (`solo_catalogo = TRUE`) se ocultan carrito y pill de pedido para
// ofrecer un escaparate limpio sin controles desactivados.
export function EncabezadoCatalogo({
  onAbrirMenu,
  proveedor,
  esUnicoProveedor,
}: {
  onAbrirMenu?: () => void;
  proveedor?: Proveedor | null;
  esUnicoProveedor?: boolean;
}) {
  const { session, perfil } = useAuth();
  const { lineas, clienteObjetivoId } = useSolicitud();
  const { proveedores, activo: proveedorActivo } = useProveedorActivo();
  const nombreClienteObjetivo = useClienteObjetivoNombre();
  const colores = useColoresIcono();

  const proveedorMostrado = proveedor !== undefined ? proveedor : proveedorActivo;
  const unico = esUnicoProveedor ?? proveedores.length === 1;
  const esSoloCatalogo = Boolean(proveedorMostrado?.solo_catalogo);

  const totalLineas = lineas.reduce((acc, l) => acc + l.cantidad, 0);

  // El admin no ve el carrito: no tiene carrito:usar (decisión S0, 10/11/2026).
  // En modo escaparate (`solo_catalogo = TRUE`) se oculta completamente.
  const mostrarCarrito = Boolean(session) && perfil?.rol !== 'admin' && !esSoloCatalogo;

  return (
    <View className="h-16 flex-row items-center justify-between border-b border-border bg-background px-4">
      <View className="flex-1 flex-row items-center gap-2 pr-2">
        {onAbrirMenu && (
          <IconButton
            icono={Menu}
            tamano={24}
            etiquetaAccesibilidad="Abrir menú de navegación"
            onPress={onAbrirMenu}
          />
        )}
        <MarcaApp
          proveedor={proveedorMostrado}
          esUnicoProveedor={unico}
          tamanoTexto="xl"
          className="flex-1"
        />
      </View>

      <View className="flex-row items-center gap-1.5">
        {/* El carrito solo existe con sesión y en proveedores que admiten solicitudes. */}
        {mostrarCarrito && (
          <Pressable
            accessibilityRole="button"
            accessibilityLabel={
              totalLineas > 0 ? `Ver solicitud, ${totalLineas} artículos` : 'Ver solicitud'
            }
            onPress={() => router.push('/solicitud')}
            className="relative rounded-lg p-2 active:bg-muted"
          >
            <ShoppingCart size={20} color={colores.primerPlano} />
            {totalLineas > 0 && (
              <View className="absolute -right-0.5 -top-0.5 h-4 min-w-4 items-center justify-center rounded-full bg-primary px-1">
                <Text className="text-[10px] font-bold leading-tight text-primary-foreground">
                  {totalLineas}
                </Text>
              </View>
            )}
          </Pressable>
        )}

        {!esSoloCatalogo && clienteObjetivoId && (
          <Pressable
            accessibilityRole="button"
            accessibilityLabel={`Pedido para ${nombreClienteObjetivo ?? 'un cliente'}. Ver solicitud`}
            onPress={() => router.push('/solicitud')}
            className="max-w-40 rounded-full border border-border px-2 py-1 active:bg-accent"
          >
            <Text className="text-xs font-medium" numberOfLines={1}>
              Pedido para {nombreClienteObjetivo ?? 'un cliente'}
            </Text>
          </Pressable>
        )}

        {session ? (
          <AccionCuenta />
        ) : (
          <IconButton
            icono={LogIn}
            tamano={20}
            etiquetaAccesibilidad="Iniciar sesión"
            onPress={() => router.push(RUTAS.login)}
          />
        )}
      </View>
    </View>
  );
}
