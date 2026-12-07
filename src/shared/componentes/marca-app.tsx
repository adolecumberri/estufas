import { Image } from 'expo-image';
import { Boxes, Flame, Flower, Store } from 'lucide-react-native';
import * as React from 'react';
import { View } from 'react-native';

import { APP } from '@/shared/constantes';
import { temaProveedor } from '@/shared/lib/colores-proveedor';
import { useColoresIcono } from '@/shared/lib/theme';
import type { Proveedor } from '@/shared/lib/types';
import { cn } from '@/shared/lib/utils';
import { Text } from '@/shared/ui/text';

function IconoMarca({
  icono,
  size,
  color,
}: {
  icono?: string | null;
  size: number;
  color: string;
}) {
  const Icono =
    icono === 'flame' ? Flame : icono === 'flower' ? Flower : icono === 'boxes' ? Boxes : Store;
  return <Icono size={size} color={color} />;
}

// Identidad de marca en cabeceras, drawer, acceso y registro:
//   - Si el proveedor tiene `logo_url` → muestra su logo + su nombre.
//   - Si el usuario solo tiene 1 proveedor visible (`esUnicoProveedor`) → muestra
//     siempre el nombre, icono y color de ESE proveedor (efecto app propia).
//   - Si hay varios proveedores y el activo no tiene logo → marca genérica de
//     la app con icono neutro.
export function MarcaApp({
  proveedor,
  esUnicoProveedor = false,
  tamanoTexto = 'xl',
  className,
}: {
  proveedor?: Proveedor | null;
  esUnicoProveedor?: boolean;
  tamanoTexto?: 'lg' | 'xl';
  className?: string;
}) {
  const colores = useColoresIcono();
  const logoUrl = proveedor?.logo_url?.trim() || null;
  const usarMarcaProveedor = Boolean(proveedor && (logoUrl || esUnicoProveedor));
  const tema = temaProveedor(usarMarcaProveedor ? proveedor?.color : null);
  const titulo = usarMarcaProveedor && proveedor?.nombre ? proveedor.nombre : APP.nombre;
  const iconSize = tamanoTexto === 'lg' ? 18 : 20;

  return (
    <View className={cn('flex-row items-center gap-2', className)}>
      {logoUrl ? (
        <Image
          source={{ uri: logoUrl }}
          className="h-8 w-8 rounded-lg bg-muted"
          contentFit="contain"
          transition={200}
        />
      ) : (
        <View
          className={cn(
            'h-8 w-8 items-center justify-center rounded-lg',
            !(usarMarcaProveedor && proveedor?.color) && 'bg-primary/10'
          )}
          style={
            usarMarcaProveedor && proveedor?.color ? { backgroundColor: tema.tinte } : undefined
          }
        >
          <IconoMarca
            icono={usarMarcaProveedor ? proveedor?.icono : null}
            size={iconSize}
            color={usarMarcaProveedor && proveedor?.color ? tema.base : colores.primario}
          />
        </View>
      )}
      <Text
        numberOfLines={1}
        className={cn(
          'flex-shrink font-bold tracking-tight',
          tamanoTexto === 'lg' ? 'text-lg' : 'text-xl'
        )}
      >
        {titulo}
      </Text>
    </View>
  );
}
