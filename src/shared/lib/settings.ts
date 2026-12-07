import Constants from 'expo-constants';

// Variantes de UI de producto configurables desde `settings.env`
// (clave `EXPO_PUBLIC_PRODUCT_UI_VARIANT`, con alias `v1`/`v2`).
export type ProductUiVariant = 'clasica' | 'editorial';

interface ExtraConSettings {
  settings?: {
    productUiVariant?: string;
  };
}

function normalizarVariante(valor: string | null | undefined): ProductUiVariant {
  const limpio = valor?.trim().toLowerCase();
  if (limpio === 'editorial' || limpio === 'v2' || limpio === '2') {
    return 'editorial';
  }
  return 'clasica';
}

const extra = Constants.expoConfig?.extra as ExtraConSettings | undefined;

export const PRODUCT_UI_VARIANT: ProductUiVariant = normalizarVariante(
  process.env.EXPO_PUBLIC_PRODUCT_UI_VARIANT ?? extra?.settings?.productUiVariant
);

export const esVarianteProductoEditorial = PRODUCT_UI_VARIANT === 'editorial';
