# Portal Code — Bootstrap de instalación

Instalador de **Portal Code** (PortalUP Stack) para puestos nuevos. Este repo es público
solo para que el instalador sea descargable sin autenticación; el producto vive en el
repo privado `fdirico/PortalupStack` y sus binarios se distribuyen por GitHub Releases
(requieren un token con `contents:read`).

## Instalación

En PowerShell, desde cualquier directorio:

```powershell
irm https://raw.githubusercontent.com/fdirico/portalup-bootstrap/main/setup-puesto.ps1 -OutFile setup-puesto.ps1
.\setup-puesto.ps1              # canal estable
.\setup-puesto.ps1 -Channel qa  # canal QA (pre-releases)
.\setup-puesto.ps1 -DevMode     # puesto de desarrollo (clona/actualiza el código)
```

El script resuelve el token de GitHub automáticamente (config del puesto → variables de
entorno → `gh` CLI → credenciales git) y solo lo pide si no lo encuentra. El token pegado
a mano se guarda en `~/.portalup/config.json` y no se vuelve a pedir.

## Mantenimiento

Este repo es un **espejo**: la fuente de verdad de `setup-puesto.ps1` es
`fdirico/PortalupStack/scripts/setup-puesto.ps1`. Al modificar el script allá, copiar la
nueva versión acá (y actualizar su `$SetupVersion`).
