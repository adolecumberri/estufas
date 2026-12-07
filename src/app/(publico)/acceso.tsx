import { router } from 'expo-router';
import { vars } from 'nativewind';
import * as React from 'react';
import { ActivityIndicator, Pressable, View } from 'react-native';

import { MarcaApp } from '@/shared/componentes/marca-app';
import { ScreenScroll } from '@/shared/componentes/screen';
import { FormField } from '@/shared/ui';
import { Button } from '@/shared/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/shared/ui/card';
import { Input } from '@/shared/ui/input';
import { Text } from '@/shared/ui/text';
import { APP } from '@/shared/constantes';
import { useAuth } from '@/features/auth/use-auth';
import { useProveedorActivo } from '@/features/catalogo/proveedor-activo-contexto';
import { tripletProveedor, tripletTextoSobreProveedor } from '@/shared/lib/colores-proveedor';
import { useColoresIcono } from '@/shared/lib/theme';

export default function Acceso() {
  const { iniciarSesion, perfil } = useAuth();
  const { proveedores } = useProveedorActivo();
  const colores = useColoresIcono();
  const proveedorUnico = proveedores.length === 1 ? proveedores[0] : null;
  const nombreMarca = proveedorUnico?.nombre ?? APP.nombre;

  const [email, setEmail] = React.useState('');
  const [password, setPassword] = React.useState('');
  const [error, setError] = React.useState<string | null>(null);
  const [enviando, setEnviando] = React.useState(false);

  const destinoPorRol = (rol?: string | null) => {
    if (rol === 'admin') return '/gestion';
    if (rol === 'comercial') return '/cartera';
    return '/pedidos';
  };

  const entrar = async () => {
    if (!email.trim() || !password) {
      setError('Introduce email y contraseña.');
      return;
    }
    setEnviando(true);
    setError(null);
    const err = await iniciarSesion(email, password);
    setEnviando(false);
    if (err) {
      setError(err);
      return;
    }
    // El perfil se refresca dentro de iniciarSesion; navegamos según el rol actual.
    router.replace(destinoPorRol(perfil?.rol));
  };

  return (
    <ScreenScroll
      contentClassName="flex-1 justify-center"
      style={vars({
        '--primary': tripletProveedor(proveedorUnico?.color ?? null),
        '--primary-foreground': tripletTextoSobreProveedor(proveedorUnico?.color ?? null),
      })}
    >
      <Card className="w-full max-w-sm self-center">
        <CardHeader className="gap-4">
          <MarcaApp
            proveedor={proveedorUnico}
            esUnicoProveedor={Boolean(proveedorUnico)}
            tamanoTexto="xl"
          />
          <View className="gap-1.5">
            <CardTitle className="text-2xl font-bold">Inicia sesión</CardTitle>
            <Text className="text-sm text-muted-foreground">
              Accede a tu área de {nombreMarca} para consultar tus tarifas y solicitudes.
            </Text>
          </View>
        </CardHeader>
        <CardContent className="gap-4">
          <FormField etiqueta="Email">
            <Input
              className="h-11 rounded-lg sm:h-11"
              autoCapitalize="none"
              keyboardType="email-address"
              autoComplete="email"
              value={email}
              onChangeText={setEmail}
              placeholder="tu@email.com"
            />
          </FormField>
          <FormField etiqueta="Contraseña">
            <Input
              className="h-11 rounded-lg sm:h-11"
              secureTextEntry
              value={password}
              onChangeText={setPassword}
              placeholder="••••••••"
              onSubmitEditing={() => void entrar()}
            />
          </FormField>
          {error && <Text className="text-sm text-destructive">{error}</Text>}
          <Button className="h-11 w-full sm:h-11" disabled={enviando} onPress={() => void entrar()}>
            {enviando ? <ActivityIndicator color={colores.primarioClaro} /> : <Text>Entrar</Text>}
          </Button>
          <Pressable
            accessibilityRole="link"
            className="self-center py-1"
            onPress={() => router.push('/registro')}
          >
            <Text className="text-sm font-medium text-primary">¿No tienes cuenta? Regístrate</Text>
          </Pressable>
          <Button variant="ghost" className="w-full" onPress={() => router.replace('/')}>
            <Text className="text-sm text-muted-foreground">Volver al catálogo</Text>
          </Button>
          {__DEV__ && (
            <Pressable
              accessibilityRole="link"
              className="self-center py-1"
              // '/dev/acceso' aún no está en los tipos generados de rutas
              // (.expo/types/router.d.ts): se regeneran al arrancar el dev
              // server. El `as never` mantiene el typecheck verde hasta entonces.
              onPress={() => router.push('/dev/acceso' as never)}
            >
              <Text className="text-xs text-muted-foreground underline">Acceso rápido (dev)</Text>
            </Pressable>
          )}
        </CardContent>
      </Card>
    </ScreenScroll>
  );
}
