# Importar y exportar

Dos formas de no empezar de cero: traer los remotos que ya tienes en **rclone**, y llevar la **configuración de
iCloudy** de un Mac a otro (o guardarla aparte). Las dos están en **Configuración → Importar y exportar** y en el menú
**Archivo**; la de rclone, también al final de «Añade tu nube». En las dos se ve antes todo lo que va a pasar, y nada
se guarda hasta que lo confirmas.

## Remotos de rclone

iCloudy lee `~/.config/rclone/rclone.conf`. Bajo la sandbox no puede abrirlo sin tu permiso, así que la primera vez
lo eliges en un panel que ya se abre en esa carpeta; también puedes elegir cualquier otro archivo.

### Qué se lee

El archivo se lee como lo lee rclone (goconfig), comprobado contra `rclone config dump`:

- `#` y `;` son comentarios solo al principio de la línea; después del `=` todo es valor, sin comentarios en línea.
- Un valor entre comillas invertidas (`` `…` ``) o triples (`"""…"""`) pierde esas comillas; las comillas simples o
  dobles normales se quedan como parte del valor.
- Una clave repetida se queda con el último valor, y una sección repetida se une a la primera.
- Un `rclone.conf` **cifrado** con contraseña de configuración (empieza por `RCLONE_ENCRYPT_V0:`) no se lee: iCloudy
  lo dice y explica cómo descifrarlo (`rclone config encryption remove`) o exportar una copia sin cifrar.

### Contraseñas «ofuscadas»

rclone guarda `pass`, `key_file_pass` y otras contraseñas **ofuscadas**, no cifradas: AES-256-CTR con una clave fija
que es la misma en todas las copias de rclone y está publicada en su código, con un IV aleatorio delante, todo en
base64url sin relleno. Sirve para que nadie la lea por encima del hombro, nada más. Por eso iCloudy puede recuperarla
sin preguntarte (como `rclone reveal`), y por eso el archivo merece el mismo cuidado que las contraseñas. Un valor que
no tiene esa forma (escrito a mano, por ejemplo) deja ese remoto fuera con el motivo.

### Qué se convierte en qué

| Tipo de rclone | En iCloudy | Qué se lleva | Qué no |
|---|---|---|---|
| `webdav` | WebDAV | `url`, `user`, `pass`; `vendor = nextcloud` activa las funciones de Nextcloud; `bearer_token` como token | `bearer_token_command` (no ejecuta programas), `headers`; `vendor = sharepoint*` se salta (usa la cuenta de OneDrive) |
| `sftp` | SFTP | `host`, `port`, `user` (si falta, el usuario del Mac, como rclone), `pass`, `key_pem`, `key_file` y `key_file_pass`; `host_keys` fija la clave del servidor | El agente SSH (`key_use_agent`), `known_hosts_file` (la clave se comprueba al conectar), cifrados antiguos |
| `ftp` | FTP | `host`, `port` (21 si falta, también con TLS, como rclone), `user`, `pass`; `tls` → FTPS implícito, `explicit_tls` → FTPS explícito | `no_check_certificate`: iCloudy siempre comprueba el certificado. FTP sin cifrar a un servidor de fuera de la red local solo se importa si lo aceptas en la hoja, como en el formulario |
| `s3` | S3 | `provider` (AWS, Cloudflare R2, Wasabi, Scaleway, DigitalOcean, Storj, iDrive e2; Backblaze por su `endpoint`; el resto como compatible), `endpoint`, `region`, `access_key_id`, `secret_access_key`, `session_token`, `force_path_style`; `env_auth` con `profile` toma las claves de ese perfil de `~/.aws/credentials` | Variables de entorno y roles de instancia |
| `azureblob` | Azure Blob | `account` + `key` (clave compartida), o `sas_url` (cuenta, contenedor y token SAS); `endpoint` | Entra ID, identidad administrada, `env_auth`, cadena de conexión, emulador |
| `drive`, `onedrive`, `dropbox`, `box`, `pcloud` | Google Drive, OneDrive, Dropbox, Box, pCloud | Nada: aparecen como «necesita iniciar sesión», con un botón para el inicio de sesión de iCloudy | **Los tokens de rclone**: son del identificador de cliente de rclone y no se reutilizan nunca |
| `crypt` | — | — | El cifrado de rclone no es el de Cryptomator; se dice qué remoto envuelve, que se importa por su cuenta |
| `union`, `combine`, `alias`, `chunker`, `hasher`, `compress`, `cache` | — | — | Combinan otros remotos: se importan los de debajo |
| `mega` | — | — | Tiene su propio inicio de sesión (cifrado y verificación en dos pasos): se conecta desde «Añade tu nube» |
| `local`, `smb`, `b2` y el resto | — | — | Cada uno dice qué hacer: un volumen, montar en el Finder, S3 con clave de aplicación… |

Si un remoto necesita un archivo que la sandbox no deja leer (la clave de `key_file`, o `~/.aws/credentials` para
`env_auth`), la hoja lo pide con «Elegir archivo…».

### La revisión

Cada remoto sale con lo que se creará (proveedor, dirección, usuario; nunca la contraseña), sus avisos y una casilla.
Los que ya están conectados en iCloudy aparecen sin marcar: importarlos sustituye su contraseña.

Por defecto **cada conexión se comprueba** antes de guardarla, con el mismo inicio de sesión que los formularios: si el
servidor rechaza la contraseña, de ese remoto no se guarda nada, y SFTP pide confiar en la clave del servidor si rclone
no la tenía fijada en `host_keys`. Se puede desmarcar «Comprobar cada conexión» para guardarlos sin conectar (la cuenta
es la misma que daría la comprobación); los SFTP sin clave fijada se comprueban igualmente, porque sin ella la sesión
se rechazaría. Las contraseñas van al Llavero exactamente como en un inicio de sesión manual.

## Configuración de iCloudy

### Qué se exporta

| Va | No va |
|---|---|
| Cuentas: identidad, servidor, opciones y su aspecto (alias, color, icono) | La demo y las cuentas de las bóvedas de Cryptomator |
| Reflejos: carpeta local, carpeta remota, modo, opciones, exclusiones, programación y pausa | El estado de la pasada en curso, errores y conflictos pendientes |
| Las líneas base de los reflejos, **solo si se pide** | — |
| Trabajos guardados (su definición) | Cómo fue su última pasada |
| Favoritos y búsquedas guardadas | Historial, cola, cachés, copias sin conexión, índice de Spotlight |
| Ajustes que cambian el comportamiento: cola, límites de velocidad (también por cuenta), horario, sin conexión, vista previa, columnas, barra de menús… | La integración con el Finder (depende de cómo esté firmada cada copia), las fechas del aviso de versiones |
| Contraseñas, tokens y secretos de cliente OAuth, **solo si se pide**, cifrados | — |

Los marcadores de seguridad de los volúmenes y los reflejos viajan tal cual: en el mismo Mac siguen valiendo; en otro
no, y la carpeta habrá que elegirla de nuevo.

### El archivo

Una línea de cabecera, `ICLOUDY-CONFIG 1`, y después JSON con las claves ordenadas. El número es la versión del
formato: un archivo de un formato más nuevo se rechaza diciendo que hay que actualizar iCloudy, y uno cuya cabecera no
coincide con el contenido se da por dañado.

Si se incluyen los secretos, van en una sola caja **AES-256-GCM** con una clave de 32 bytes derivada de tu contraseña
con **scrypt** (N = 2¹⁵, r = 8, p = 1 y una sal aleatoria de 32 bytes, apuntados en el archivo; al abrir se rechazan
parámetros desmesurados). Los datos asociados de la caja son la cabecera y la identidad y dirección de cada cuenta: si
alguien cambia en la parte legible la dirección de un servidor para que la contraseña viaje a otro sitio, la caja ya
no abre. Una contraseña equivocada y un archivo modificado dan el mismo error, a propósito. iCloudy no guarda la
contraseña del archivo: sin ella, los secretos no se recuperan.

### Al importar

Primero se ve qué trae y qué ya tienes; nada que exista se sustituye:

- **Cuentas**: una con el mismo identificador, o con el mismo proveedor, servidor y usuario, se deja como está. Las
  nuevas sin secretos (porque el archivo no los trae o porque decides importar sin ellos) llegan **pidiendo iniciar
  sesión**; las carpetas del Mac no tienen sesión que perder.
- **Reflejos**: uno sobre una carpeta que ya se refleja aquí se deja fuera. Si la carpeta local **no existe en este
  Mac**, o su cuenta no está, llega **en pausa** con el motivo a la vista; los demás empiezan a sincronizar.
- **Trabajos** con un nombre que ya existe, **favoritos** que ya están y **búsquedas** con el mismo nombre se dejan.
- **Ajustes**: solo se listan los que difieren de los de este Mac, y solo se aplican si marcas la casilla. Algunos se
  notan al volver a abrir iCloudy.

## Dónde está en el código

- `Accounts/RcloneConfig.swift`: el lector del archivo y `RcloneObscure` (revelar y ofuscar).
- `Accounts/RcloneImport.swift`: la tabla de conversión, las cuentas sin conectar y `AppModel.importRclone`.
- `Persistence/ConfigurationArchive.swift`: el formato, el cifrado y el plan de importación.
- `Persistence/AppModel+ConfigurationArchive.swift`: exportar desde el modelo y aplicar el plan.
- `Views/Settings/ConfigTransferViews.swift`: la pestaña de ajustes y las tres hojas.
- Pruebas: `RcloneImportTests` (con vectores escritos por `rclone obscure`) y `ConfigurationArchiveTests`.
