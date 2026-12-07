const fs = require('fs');
const path = require('path');

// Lee pares CLAVE=VALOR de settings.env sin dependencias externas.
function leerSettingsEnv(rutaArchivo) {
  const resultado = {};
  if (!fs.existsSync(rutaArchivo)) return resultado;
  const contenido = fs.readFileSync(rutaArchivo, 'utf8');
  for (const lineaCruda of contenido.split(/\r?\n/)) {
    const linea = lineaCruda.trim();
    if (!linea || linea.startsWith('#')) continue;
    const idx = linea.indexOf('=');
    if (idx <= 0) continue;
    const clave = linea.slice(0, idx).trim();
    let valor = linea.slice(idx + 1).trim();
    if (
      (valor.startsWith('"') && valor.endsWith('"')) ||
      (valor.startsWith("'") && valor.endsWith("'"))
    ) {
      valor = valor.slice(1, -1);
    }
    if (clave) resultado[clave] = valor;
  }
  return resultado;
}

module.exports = ({ config }) => {
  const settings = leerSettingsEnv(path.join(__dirname, 'settings.env'));
  const productUiVariant =
    process.env.EXPO_PUBLIC_PRODUCT_UI_VARIANT ??
    settings.EXPO_PUBLIC_PRODUCT_UI_VARIANT ??
    settings.PRODUCT_UI_VARIANT ??
    'clasica';

  return {
    ...config,
    extra: {
      ...(config.extra ?? {}),
      settings: {
        productUiVariant,
      },
    },
  };
};
