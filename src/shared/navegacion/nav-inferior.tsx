import { router, type Href } from 'expo-router';
import {
  FilePlus2,
  LayoutGrid,
  LogIn,
  ReceiptText,
  ShieldCheck,
  Wallet,
  type LucideIcon,
} from 'lucide-react-native';
import * as React from 'react';
import { Pressable, View } from 'react-native';
import { useSafeAreaInsets } from 'react-native-safe-area-context';

import { Text } from '@/shared/ui/text';
import { RUTAS } from '@/shared/constantes';
import { useSolicitud } from '@/features/carrito/contexto';
import { useAuth } from '@/features/auth/use-auth';
import { useProveedorActivo } from '@/features/catalogo/proveedor-activo-contexto';
import { usePermisos } from '@/shared/seguridad/use-permisos';
import type { Cap } from '@/shared/seguridad/capacidades';
import { temaProveedor } from '@/shared/lib/colores-proveedor';
import { useColoresIcono } from '@/shared/lib/theme';
import { cn } from '@/shared/lib/utils';

type PestanaNav = 'catalogo' | 'solicitud' | 'pedidos' | 'cartera' | 'gestion' | 'acceso';

type Pestana = {
  id: PestanaNav;
  etiqueta: string;
  icono: LucideIcon;
  ruta: Href;
  // Capacidad(es) exigida(s) para ver la pestaña (matriz
  // docs/ARQUITECTURA_ROLES.md §4). Varias capacidades = basta una (OR).
  caps?: Cap[];
};

const PESTANAS: Pestana[] = [
  {
    id: 'catalogo',
    etiqueta: 'Catálogo',
    icono: LayoutGrid,
    ruta: RUTAS.catalogo,
    caps: ['catalogo:ver_general', 'catalogo:ver_proveedores_propios'],
  },
  {
    id: 'solicitud',
    etiqueta: 'Solicitud',
    icono: FilePlus2,
    ruta: '/solicitud',
    caps: ['carrito:usar'],
  },
  {
    id: 'pedidos',
    etiqueta: 'Pedidos',
    icono: ReceiptText,
    ruta: RUTAS.pedidos,
    caps: ['pedidos:crear_propio', 'pedidos:confirmar'],
  },
  {
    id: 'cartera',
    etiqueta: 'Cartera',
    icono: Wallet,
    ruta: RUTAS.cartera,
    caps: ['cartera:ver_clientes'],
  },
  {
    id: 'gestion',
    etiqueta: 'Gestión',
    icono: ShieldCheck,
    ruta: RUTAS.gestion,
    caps: ['admin:acceder'],
  },
];

// Sin sesión solo se ofrecen catálogo e inicio de sesión: añadir al pedido o
// consultar pedidos requiere cuenta.
const PESTANAS_ANONIMAS: Pestana[] = [
  { id: 'catalogo', etiqueta: 'Catálogo', icono: LayoutGrid, ruta: RUTAS.catalogo },
  { id: 'acceso', etiqueta: 'Iniciar sesión', icono: LogIn, ruta: RUTAS.login },
];

// Barra de pestañas inferior compartida (diseño Stitch): fondo semántico,
// acento primario en la pestaña activa y punto indicador en "Solicitud" cuando
// el carrito tiene líneas. Respeta el modo escaparate (`solo_catalogo = TRUE`):
// oculta Solicitud para un proveedor solo catálogo y oculta Pedidos cuando
// TODOS los proveedores visibles son solo catálogo.
export function NavInferior({
  activa,
}: {
  activa: 'catalogo' | 'solicitud' | 'pedidos' | 'cartera' | 'gestion';
}) {
  const insets = useSafeAreaInsets();
  const { lineas } = useSolicitud();
  const { session } = useAuth();
  const { proveedores, activo } = useProveedorActivo();
  const { puede, esAdmin } = usePermisos();
  const colores = useColoresIcono();

  const activoSoloCatalogo = Boolean(activo?.solo_catalogo);
  const todosSoloCatalogo =
    proveedores.length > 0 && proveedores.every((p) => Boolean(p.solo_catalogo));

  const pestanas = React.useMemo(() => {
    if (!session) return PESTANAS_ANONIMAS;
    return PESTANAS.filter((p) => {
      if (!p.caps || !p.caps.some((c) => puede(c))) return false;
      // El admin NO ve Pedidos ni Cartera globales: su acceso a ellos es
      // SIEMPRE scoped desde /gestion/comerciales/[id] con ?comercial=<id>
      // (feedback 10/11). Su set por defecto: Catálogo + Gestión.
      if (esAdmin && (p.id === 'pedidos' || p.id === 'cartera')) return false;
      // Modo escaparate: si el proveedor activo es solo catálogo, se oculta
      // Solicitud; si TODOS los proveedores visibles son solo catálogo, también
      // se oculta Pedidos (flujo comercial/admin sigue viendo Cartera/Gestión).
      if (p.id === 'solicitud' && (activoSoloCatalogo || todosSoloCatalogo)) return false;
      if (p.id === 'pedidos' && todosSoloCatalogo) return false;
      return true;
    });
  }, [session, puede, esAdmin, activoSoloCatalogo, todosSoloCatalogo]);

  // Escaparate puro (p. ej. cliente cuya única vista disponible es Catálogo):
  // no mostrar una barra inferior con una sola pestaña redundante.
  if (session && pestanas.length <= 1) return null;

  return (
    <View
      className="absolute bottom-0 left-0 right-0 h-16 flex-row items-center justify-around border-t border-border bg-background px-2"
      style={{ height: 64 + insets.bottom, paddingBottom: insets.bottom }}
    >
      {pestanas.map(({ id, etiqueta, icono: Icono, ruta }) => {
        const esActiva = id === activa;
        return (
          <Pressable
            key={id}
            onPress={() => {
              if (esActiva) return;
              router.push(ruta);
            }}
            className="relative flex-col items-center justify-center gap-0.5 py-1 active:opacity-70"
          >
            <Icono
              size={24}
              color={
                esActiva
                  ? activa === 'catalogo' && activo?.color
                    ? temaProveedor(activo.color).base
                    : colores.primario
                  : colores.tenue
              }
            />
            {id === 'solicitud' && lineas.length > 0 && (
              <View className="absolute right-2 top-0 h-2 w-2 rounded-full bg-primary ring-2 ring-white" />
            )}
            <Text
              className={cn(
                'text-[11px] leading-tight',
                esActiva ? 'font-medium text-primary' : 'text-muted-foreground'
              )}
            >
              {etiqueta}
            </Text>
          </Pressable>
        );
      })}
    </View>
  );
}
