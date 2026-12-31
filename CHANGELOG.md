# Registro de cambios

Las versiones siguen [SemVer](https://semver.org/lang/es/). Mientras el número mayor sea `0`, la app se considera
en desarrollo: puede haber cambios que rompan cosas entre versiones menores, y así se dirá aquí.

## Sin publicar

### Corregido: la auditoría previa a la primera versión firmada

Lo que encontró la revisión del 24 de diciembre, cada cosa con su prueba (`PreSaleAuditTests` y las de FTP y
Cryptomator):

- **Un nombre de la nube ya no se convierte en una ruta del Mac.** La sincronización en ambos sentidos usaba el nombre
  remoto tal cual: un archivo de Drive llamado `Informe 1/2.pdf` acababa como subcarpeta, y uno llamado `../../algo`
  en una carpeta compartida podía escribir o mandar a la papelera fuera de la carpeta elegida. Esos elementos, y dos
  de una misma carpeta con el mismo nombre, se dejan como están y el informe los cuenta; además, cada ruta local de
  una pasada se comprueba contra la carpeta reflejada.
- **Lo guardado en otra app y no subido ya no se pierde al salir.** Las copias de «Abrir con» vivían en la caché y la
  sesión solo en memoria: cerrar iCloudy, un cuelgue o reiniciar el Mac borraban el trabajo sin aviso. Ahora las
  sesiones se apuntan en disco, las copias están en Application Support, al salir se avisa y al volver a abrir lo
  pendiente reaparece como «Cambiado, sin subir».
- **Vaciar una carpeta pequeña también pregunta.** El freno de borrado masivo solo saltaba a partir de diez archivos:
  un reflejo de ocho documentos cuya carpeta aparecía vacía (un volumen sin montar) se borraba entero de la nube.
- **Un servidor SSH ya no puede cerrar la app** con una longitud de paquete falsa (cifrado `aes-ctr` sin ETM).
- **FTP cifra por omisión.** El formulario propone FTPS explícito, y conectar sin cifrar a un servidor de fuera de la
  red local exige marcarlo a propósito, como ya pasaba con `http://` en WebDAV, S3 y Azure.
- **FTP no sobrescribe al renombrar, mover o deshacer:** el destino se comprueba antes, porque `RNTO` reemplaza en
  silencio y FTP no tiene papelera. Al reemplazar en servidores que rechazan `RNTO` sobre un archivo existente, el
  antiguo se aparta y se restaura si falla, en vez de borrarse antes.
- **Duplicados: una carpeta que sincroniza otra app y su nube son el mismo archivo.** `~/Dropbox`, iCloud Drive o
  `~/Library/CloudStorage` contra su propia cuenta ya no se marcan solos, y la confirmación avisa si se marcan a mano.
- **Cryptomator: un movimiento que falla a medias se deshace**, en vez de dejar el archivo en el directorio nuevo con
  un nombre que ningún cliente puede descifrar.
- **El aviso de actualizaciones solo enlaza a las versiones del proyecto en GitHub**; un enlace a cualquier otro sitio
  se rechaza.
- **Deshacer y rehacer comprueban la carpeta antes de renombrar o mover**, en todas las nubes: si otro elemento ha
  tomado el nombre desde entonces, no se toca nada.
- **Un renombrado por lotes que falla a medias devuelve cada nombre**, en vez de dejar archivos ocultos con nombres
  temporales `.icloudy-…`.
- **Cryptomator no crea dos veces la misma carpeta de almacenamiento** cuando varios trabajos la necesitan a la vez.
- **Una sincronización que se corta apunta igualmente las fechas de lo que subió**, así que la siguiente pasada no lo
  toma por cambios hechos en la nube.
- **La primera sincronización ya no da por iguales dos versiones solo por medir lo mismo:** donde la nube publica una
  suma, se comprueba el contenido, y si difiere es un conflicto. Sin suma, sigue decidiendo el tamaño.
- **Un enlace `icloudy://open` a un archivo lo muestra seleccionado en su carpeta, sin abrir la vista previa:** una
  página web ya no puede hacer que se descargue un archivo de tu nube.

### Distribución

- **El paquete de publicación es universal** (Apple silicon e Intel); el de depuración sigue siendo solo para este Mac.
  `ICLOUDY_UNIVERSAL=0` o `=1` cambia cualquiera de los dos.
- **La extensión del Finder lleva la versión de la app**, escrita por `build-app.sh`, en vez de un `0.7.0` fijo.

### Añadido

- **Funciones de los proveedores que iCloudy no usaba.** Cada una con sus pruebas en `ServerSideFeaturesTests` y
  `SFTPResumeTests`:
  - **Búsqueda en el servidor en Nextcloud** (`SEARCH` con DASL sobre `/files/{usuario}`, por páginas) y en los
    servidores WebDAV que anuncian DASL. Si el servidor la rechaza, se recorre el árbol como antes.
  - **Dropbox: «Compartido conmigo»**, con las carpetas que otros comparten contigo y los archivos recibidos.
    «Recientes» sigue sin estar: la API pública de Dropbox no tiene esa lista.
  - **Box: «Recientes»** (`/recent_items`) y **«Compartido conmigo»** (lo que hay en la raíz cuyo propietario es otra
    persona, donde Box deja cada colaboración aceptada).
  - **Dropbox sube en una sola llamada** los archivos de hasta 150 MB, con el `content_hash` comprobado por Dropbox y
    por iCloudy; los mayores siguen yendo por sesión. Reemplazar un archivo que iCloudy acaba de listar es una
    actualización de esa revisión: si otro dispositivo lo cambió mientras tanto, la transferencia acaba en un
    conflicto que lo explica en lugar de sobrescribirlo.
  - **SFTP copia dentro de la cuenta**: en el servidor con `copy-data` (OpenSSH 9.0 o posterior), y a través del Mac,
    con nombre oculto hasta terminar, donde no lo hay. Antes no copiaba.
- **Bienvenida guiada.** Sin ninguna cuenta (el primer arranque, o tras desconectar la última), la ventana enseña qué
  es iCloudy, cada tipo de nube agrupado —nubes personales, servidores y NAS, almacenamiento de objetos y
  experimentales—, cada uno con su forma de conectar de siempre, los servidores con la dirección ya puesta, la cuenta
  de demostración y una línea sobre privacidad (sin servidores intermedios). Tras conectar la primera cuenta ofrece tres
  ideas para seguir: favoritos, reflejos y el icono de la barra de menús.
- **Bloquear iCloudy con Touch ID o la contraseña del Mac** (Configuración › Bloqueo, apagado por omisión): al abrir,
  tras 1, 5, 15 o 60 minutos sin uso y al dormir el Mac o bloquear la pantalla. Bloqueada, la ventana muestra el
  candado en lugar de los archivos, el menú de la barra no enseña cuentas, y los enlaces, la línea de órdenes,
  AppleScript, Atajos, Servicios, el Dock y Spotlight se rechazan con un aviso claro hasta desbloquear. Las
  transferencias y los reflejos siguen. Es un bloqueo de la interfaz: el disco y el Llavero no se cifran de nuevo.
### Añadido: descargas que se reanudan y vídeo que suena mientras llega

- **Las descargas siguen donde se cortaron** en Google Drive, OneDrive, Dropbox, Box, S3, Azure, WebDAV y pCloud,
  como ya hacía SFTP. Un corte de red, un 5xx o un 429 (con su `Retry-After`) se reintentan dentro de la misma
  descarga pidiendo solo lo que falta (`Range` con `If-Range` atado a la versión de los bytes que ya hay); si el
  servidor ignora el rango o el archivo cambió, responde con el archivo entero y se empieza de cero, nunca se cosen
  dos versiones. En la cola, una descarga en pausa o fallida conserva su parcial y continúa desde él al reanudarla,
  también tras cerrar y abrir la app; «Limpiar» y cancelar lo borran. El tamaño y la suma se siguen comprobando sobre
  el archivo completo.
- **Audio y vídeo en la vista previa sin esperar a la descarga** en esos mismos proveedores y en SFTP: el reproductor
  pide los trozos que necesita, se leen por rangos con una pequeña lectura anticipada en memoria y no queda copia en
  el Mac. Cerrar la vista previa o saltar a otro punto cancela las lecturas pendientes. Por encima del límite de
  consentimiento se sigue preguntando; los demás proveedores, o un archivo que el reproductor no acepta así,
  descargan el archivo entero como antes.
- **Los reflejos siguen los cambios de la nube en vez de recorrerla entera.** Con Google Drive, OneDrive, Dropbox y
  Box, los reflejos de descarga, en ambos sentidos y entre dos nubes guardan el árbol remoto y, en cada pasada y en la
  consulta de cada cinco minutos, piden solo lo que cambió desde la anterior. Si nada cambió dentro del reflejo, la
  consulta no planifica ni lista nada. Ante cualquier duda (el proveedor pide empezar de nuevo, un cambio que no se
  puede situar, más de 24 horas sin un recorrido completo) se recorre como siempre, y un plan que borraría algo se
  rehace con un recorrido completo antes de tocar nada. Detalles en [DETALLES.md](docs/DETALLES.md).
- **Importar de rclone.** Configuración → Importar y exportar, el menú Archivo o «Añade tu nube» leen tu
  `rclone.conf` y muestran cada remoto con lo que se creará, sus avisos y una casilla, sin guardar nada hasta que
  confirmas. WebDAV (con Nextcloud y tokens), SFTP (contraseña, `key_pem` o `key_file`, y la clave del servidor de
  `host_keys`), FTP/FTPS, S3 (con su servicio, su región y, con `env_auth`, el perfil de `~/.aws/credentials`) y Azure
  (clave o `sas_url`) pasan a ser cuentas con sus contraseñas, que rclone solo ofusca. Cada conexión se comprueba como
  en un inicio de sesión manual, o se guarda sin comprobar si lo eliges. Google Drive, OneDrive, Dropbox, Box y pCloud
  aparecen como «necesita iniciar sesión» con un botón para el de iCloudy: los tokens de rclone son de su cliente y no
  se reutilizan. `crypt`, `union`, `alias`, Mega y el resto se saltan con el motivo; un `rclone.conf` cifrado se
  rechaza explicando cómo descifrarlo. Ver [docs/IMPORTAR.md](docs/IMPORTAR.md).
- **Exportar e importar la configuración.** Un archivo (`ICLOUDY-CONFIG 1` y JSON) con las cuentas y su aspecto, los
  reflejos, los trabajos, los favoritos, las búsquedas guardadas y los ajustes; las líneas base de los reflejos y las
  contraseñas, solo si se piden, estas en una caja AES-256-GCM con clave scrypt atada a las direcciones de las
  cuentas. Al importar se ve antes qué llega y qué ya está; no se sustituye nada, las cuentas sin secretos llegan
  pidiendo iniciar sesión y los reflejos cuya carpeta no existe en este Mac llegan en pausa con el motivo.

### Corregido: formas de perder archivos al sincronizar

Seis fallos que encontró la auditoría del 4 de diciembre, cada uno con su prueba en `SyncDataLossTests`:

- **Una carpeta que no se puede leer ya no cuenta como borrada.** Una subcarpeta sin permisos o un volumen de red que
  se corta a mitad del escaneo dejaban fuera lo que tenían dentro, y la sincronización llevaba ese «borrado» a la
  nube. Ahora cualquier error de lectura para la pasada entera sin tocar nada.
- **Nombres que solo cambian en mayúsculas** (`Foo.txt` y `foo.txt` en SFTP, S3 o WebDAV, o `Fotos` aquí y `fotos`
  allí) se dejan como están en los dos lados y el informe lo dice. Antes una copia pisaba a la otra en el disco del Mac
  y la pasada siguiente borraba en la nube la que ya no veía.
- **Lo que guardas durante una sincronización larga no se sobrescribe.** Justo antes de cambiar el archivo por el
  bajado, se comprueba que sigue siendo el del escaneo; si no, se deja y la pasada siguiente lo trata como conflicto.
- **«Dejar de reflejar» para la sincronización en curso**, también entre dos nubes, en vez de dejarla subiendo y
  borrando hasta el final.
- **La limpieza de la cola ya no borra la carpeta temporal de un par de nubes** que está copiando; la del par se va
  con el par.
- **Una verificación programada que falla espera una hora** (o su periodo, si es más corto) en vez de repetirse cada
  segundo, y el motivo queda a la vista en el reflejo.

### Corregido: conexiones, Llavero y reintentos

- **SFTP ya no avisa de una «clave cambiada» que no ha cambiado.** Con una clave fijada se pide primero su algoritmo,
  como hace OpenSSH, así que un servidor que estrena una clave ed25519 sigue presentando la RSA o ECDSA conocida. La
  clave del servidor tiene que ser además del algoritmo acordado, y el código de integridad de cada paquete se compara
  en tiempo constante.
- **Dos procesos que escriben a la vez en el Llavero ya no se pisan.** La actualización solo se aplica si la entrada
  sigue en la revisión leída; si otro escribió entre medias, se relee y se aplica el cambio encima.
- **WebDAV:** crear carpetas, mover, copiar y subir se repiten tras un 429 o un 503 (servidor ocupado o en
  mantenimiento); una contraseña Basic rechazada al subir pide volver a conectar la cuenta en vez de un «HTTP 401»; y
  una ruta base como `/dav` ya no se recorta de `/davfiles/…`.
- **Google Drive muestra todas las unidades compartidas**, no solo las cien primeras.
- **Un PATCH ya no se repite por defecto** tras un error del servidor: solo los que se sabe que son idempotentes
  (renombrar y mover en Drive y OneDrive, enviar a la papelera y recuperar en Drive).

Lo siguiente es otra tanda de lo que la 0.9.0 no traía. Probado con servidores simulados, con la cuenta de demostración y con archivos hechos por
las herramientas del sistema, no contra cuentas reales ni con la app en marcha; para lo primero está la batería de
[pruebas reales](docs/PRUEBAS-REALES.md), que se salta sola mientras no se le den cuentas.

### Transferencias

- **Las descargas por HTTP se reanudan**, como ya hacían las de SFTP y sobre los mismos parciales: es lo que se cuenta
  arriba, en «descargas que se reanudan». Las dos tandas lo traían, y ha quedado la versión de arriba.
- **Varios archivos de una carpeta a la vez.** Dentro de un trabajo viajan hasta cuatro archivos en paralelo (de uno a
  ocho, en Ajustes › Transferencias). Los proveedores de una sola sesión (FTP, SFTP, Mega, O2) siguen de uno en uno,
  y las subidas a Dropbox también, porque bloquea la cuenta en cada escritura. Las partes de una subida multiparte a
  S3 van de varias en varias, sin tener nunca más de 64 MiB en memoria.
- **Mover entre nubes sobrevive al cierre.** La promesa de quitar el original cuando su copia llegue verificada se
  guarda con la transferencia. Antes vivía en memoria: cerrar iCloudy a medias convertía el movimiento en copia.

### Sincronización

- **Registro de cambios en lugar de recorrer el árbol.** Una sincronización en ambos sentidos con Drive, OneDrive,
  Dropbox o Box pregunta al registro de cambios del proveedor (una petición que casi siempre contesta «nada») y no
  lista la nube si nada toca su carpeta. Las dos tandas lo traían, y ha quedado la versión de arriba: vale también
  para los reflejos de bajada y los pares de nubes, pregunta cada cinco minutos y lista todo una vez al día.

### Uso diario

- **Comprimir y descomprimir.** «Descargar como ZIP…» para una carpeta o una selección, «Descargar y descomprimir…»
  para un .zip, y «Subir comprimido en ZIP…». El lector de ZIP es propio (no hay herramienta que llamar desde la
  sandbox): ZIP64, y rechaza rutas que saldrían del destino, enlaces y entradas que se inflan más de lo que declaran.
- **Analizar espacio.** Una tercera herramienta en la ventana de comparar y duplicados: qué ocupa cada carpeta, de
  mayor a menor y nivel a nivel, y los archivos más grandes. Solo lee listados.
- **Permisos en SFTP**: «Permisos…» ve y cambia los de un archivo o los de una carpeta con todo lo que contiene.

### Seguridad

- **Bloqueo con Touch ID.** El de arriba, que además se pide ahora antes de abrir una bóveda con la contraseña guardada
  (se puede quitar) y para desactivar el propio bloqueo. Es una pantalla de privacidad, no un cifrado.
- **Revisión de enlaces públicos.** Una vez al día, y avisando en la barra lateral: los que caducan en una semana, los
  ya caducados y los que cualquiera puede abrir sin fecha ni contraseña. No revoca nada por su cuenta.

### Pruebas

- `LiveAccountTests` recorre un proveedor entero contra una cuenta real: subir, bajar, reanudar una descarga,
  renombrar, mover, copiar, el registro de cambios y la papelera.
- `scripts/untranslated.py` lista, con las claves que emite el compilador, lo que aún no tiene traducción al inglés.

## 0.9.0 — 6 de noviembre de 2026

La versión que sale de la revisión del 5 de noviembre (`docs/REVISION-2026-11-05.md`): los fallos que encontró,
corregidos; la deuda de arquitectura, saldada; pruebas y CI que se pueden creer; y casi todas las funciones que
proponía, del explorador a los trabajos guardados, Azure, iCloud Drive y una línea de órdenes. Más de mil pruebas en
verde, también en paralelo. Lo nuevo se ha probado con servidores simulados y con la cuenta de demostración, no contra
cuentas reales: antes de la 1.0 queda un último repaso con servicios de verdad y en la app en marcha.

### Proveedores e integración

Lo nuevo de esta sección no se ha probado contra cuentas reales de cada servicio: lo cubren las pruebas con servidores
simulados y la documentación de cada uno. Se marca como 🆕 hasta que alguien lo use de verdad.

- **«Más servidores» al añadir una nube.** Hetzner Storage Box (SFTP y WebDAV), Koofr, Yandex Disk, Infomaniak
  kDrive, IONOS HiDrive, Fastmail Files, Seafile, ownCloud Infinite Scale y Nextcloud llegan con la dirección, el
  puerto y la ruta ya puestos, lo que hay que saber antes (la contraseña de aplicación, el protocolo que hay que
  activar en su panel) y un enlace a sus instrucciones. En S3 se añaden Storj e iDrive e2 a Backblaze, Wasabi y R2.
  Por debajo son cuentas WebDAV, SFTP o S3 normales: una tabla de datos, no proveedores nuevos.
- **Nextcloud inicia sesión en el navegador** (Login Flow v2): se escribe la dirección, se abre la página del propio
  servidor, se entra con lo que pida (dos pasos, SSO, llave de seguridad) y Nextcloud entrega a iCloudy una contraseña
  de aplicación solo para él, revocable desde su seguridad. Los archivos se buscan bajo el id del usuario aunque se
  entre con el correo. El formulario de usuario y contraseña sigue a mano para los servidores que lo tengan apagado.
- **Subidas grandes a Nextcloud por trozos que se reanudan** (chunking v2). Desde 32 MB, el archivo sube en trozos
  numerados a una carpeta de subida propia y un MOVE final lo deja en su sitio de una vez. Si la conexión cae, el
  reintento pregunta si la subida sigue en el servidor y continúa por el siguiente trozo; cancelar la borra. Antes
  era un único PUT que volvía a empezar desde cero.
- **WebDAV habla Digest y acepta tokens.** Un servidor que pide autenticación Digest (algunos NAS, IIS) ya no se
  rechaza: se responde con MD5 o SHA-256 y la contraseña no viaja, y una cuenta Básica cuyo servidor cambia a Digest
  lo sigue sin volver a conectarla. En «Avanzado» se puede conectar con un token de acceso OAuth (`Bearer`), para
  servidores como ownCloud Infinite Scale; iCloudy no lo renueva. Los certificados de cliente quedan fuera por ahora.
- **SFTP reanuda subidas y descargas por donde iban.** La subida guarda cada 16 MB cuánto ha confirmado el servidor
  en el parcial oculto (`.nombre.icloudy-part`) y el reintento sigue desde ahí, si el origen no ha cambiado. La
  descarga deja junto al destino un parcial con la versión que estaba bajando; si el archivo sigue igual en el
  servidor, se continúa, y si cambió, se empieza de cero. Cancelar borra los parciales.
- **iCloud Drive** 🆕, como carpeta de este Mac: se confirma una vez su carpeta y la cuenta muestra, archivo a
  archivo, si está solo en iCloud, bajando, descargado o subiendo. Abrir, previsualizar, descargar o copiar un archivo
  que solo está en iCloud pide antes la descarga y espera, sin bloquear y con opción de cancelar, y lo lee coordinado
  con iCloud. «Descargar de iCloud a este Mac» y «Quitar la descarga» están en el menú; «Mantener descargado» no,
  porque macOS no lo ofrece a las apps. Por debajo es un volumen, sin cuota: la de iCloud no se puede leer.
- **Azure Blob Storage** 🧪, con la clave de la cuenta (Shared Key, firmada en el Mac) o un token SAS. Los
  contenedores son la raíz y las carpetas, prefijos; los listados siguen los marcadores; las subidas grandes van por
  bloques con su MD5 y se reanudan; las descargas, por rangos fijados a una versión y comprobadas con `Content-MD5`;
  copiar dentro de la cuenta espera a que Azure termine antes de borrar el origen al mover. Los enlaces son SAS
  temporales de solo lectura. Cómo funciona, en [docs/AZURE.md](docs/AZURE.md).
- **Enlaces `icloudy://`.** `icloudy://open?account=…&path=/Fotos/2024` abre una carpeta (o la vista previa de un
  archivo), `reveal` abre la carpeta que lo contiene y lo selecciona, `search?q=…` busca en todas las nubes, y
  `icloudy://cuenta/ruta` es la forma corta de `open`. La cuenta se nombra por su identificador, su alias, su nombre o
  su correo. Un enlace solo enseña: nunca borra, mueve ni sube nada, y una ruta con `..` se rechaza. «Copiar enlace de
  iCloudy» en el menú de cada elemento da el enlace que lo vuelve a mostrar.
- **Más Atajos**: subir a una carpeta concreta de una cuenta, crear carpetas, mover o renombrar, enviar a la papelera
  (siempre pregunta antes, y avisa si en esa nube es definitivo), buscar devolviendo los elementos encontrados para
  usarlos en el atajo («Abrir en iCloudy» los muestra), sincronizar un reflejo concreto y crear un enlace con
  caducidad. Las frases para Siri y Spotlight van en castellano y en inglés.
- **`icloudy`, la línea de órdenes.** Va dentro de la app (`Contents/Helpers/icloudy`; un `ln -s` la deja en el
  `PATH`) y habla con iCloudy, abriéndola si hace falta: `icloudy ls trabajo:/Fotos`, `get`, `put`, `search`, `open`,
  `accounts` y `jobs run <reflejo>`. Como la app vive en la sandbox, la línea de órdenes escucha en 127.0.0.1 y la app
  se conecta a ella para responder. Solo contesta a una copia emparejada: `icloudy pair` pregunta en la ventana y
  guarda un token en `~/.config/icloudy/token`; sin él no se lista ni se envía nada. Las descargas pasan la misma
  verificación que las de la ventana y las subidas van a la cola.
- **Spotlight puede conocer una cuenta entera.** En Ajustes › Spotlight, por cuenta: iCloudy la recorre carpeta a
  carpeta, sin prisa y hasta un límite (5000 elementos por omisión), y publica los nombres y las rutas, nunca el
  contenido. Se repite una vez al día al abrir la app, vive aparte de lo abierto y los favoritos, y apagarlo lo quita
  de Spotlight sin tocar lo demás.
- **AppleScript, lo mínimo**: `list accounts`, `show "Dropbox:/Fotos"` y `search for "factura" in account "Trabajo"`,
  que devuelve lo encontrado. Funciona en la sandbox porque la app solo recibe los eventos; macOS pregunta al script
  que los envía. Como los enlaces, solo enseña: nada borra, mueve ni sube.
### Distribución

Lo necesario para que iCloudy se descargue y se abra sin Xcode. Todo funciona ya sin cuenta de Apple, marcado como
«sin firmar», y se firma y notariza solo en cuanto existan los secretos (`docs/DISTRIBUCION.md`).

- **Avisa de las versiones nuevas, sin instalar nada.** «Buscar actualizaciones…», en el menú de la app, pide a
  GitHub la ficha de la última versión y, si hay una más nueva, enseña sus notas, el enlace de descarga y la suma
  SHA-256 para comprobarla. En Ajustes › Actualizaciones se puede pedir que lo mire una vez al día; viene apagado,
  porque sería la primera petición a alguien que no es una de tus nubes.
- **La versión se escribe en un solo sitio**, el archivo `VERSION`; el número de compilación es el de commits. Una
  comprobación en la CI falla si el README o el registro de cambios dicen otra cosa.
- **Paquetes `.zip` y `.dmg`** con su `SHA256SUMS.txt` (`scripts/package.sh`), firma Developer ID con *hardened
  runtime* y notarización grapada (`scripts/notarize.sh`), que no hace nada y lo dice mientras no haya identidad.
- **Cada etiqueta `v…` publica la versión en GitHub** con la sección de este registro como notas, los paquetes, las
  sumas, el aviso de versiones y el cask de Homebrew relleno. La CI de cada PR empaqueta también, para que no se
  rompa entre versiones.
- **Mac App Store: no**, por la GPL-3.0, los clientes OAuth dentro del paquete y las API no documentadas de Mega y
  O2. La decisión, razonada, está en `docs/DISTRIBUCION.md`.

### Explorador

- **Ordenar por columna, en los dos sentidos.** Un clic en la cabecera ordena por esa columna y otro le da la vuelta;
  el menú de orden dice lo mismo («Más recientes primero», «De la Z a la A») y la cuadrícula sigue el mismo orden.
  Cada pestaña guarda el suyo. Las carpetas siguen arriba en cualquier sentido.
- **Columnas a elegir**: además de Nombre, Modificado y Tamaño, la lista puede mostrar Tipo (con el nombre que da el
  Mac a cada formato), la suma de comprobación que lista el proveedor y el estado (copia en este Mac, sin conexión).
  Se muestran u ocultan desde el menú contextual de la cabecera o desde Visualización › Columnas, y su ancho y orden
  se recuerdan.
- **Agrupar la lista** por tipo («Imágenes», «PDF», «Hojas de cálculo»…) o por fecha («Hoy», «Ayer», «Últimos 7
  días»…), desde el menú de orden. La búsqueda global agrupa además por cuenta, para ver de qué nube viene cada
  resultado sin leer la columna.
- **Ir a la carpeta… (⇧⌘G)**, en el nuevo menú Ir: una ruta escrita a mano, en la cuenta abierta o en otra si va su
  nombre delante («Dropbox:/Fotos/2024»). Si la ruta acaba en un archivo, se abre su carpeta con el archivo
  seleccionado. Las migas también se pueden escribir: el lápiz que hay a su derecha, o ⌘L, las convierte en un campo
  de ruta; Intro va y Escape las devuelve.
- **Carpetas recientes**: las veinte últimas carpetas abiertas, de cualquier pestaña, panel o cuenta, debajo de los
  favoritos y en el menú Ir. Se guardan entre sesiones; una carpeta renombrada sigue en la lista con su nombre nuevo,
  y una movida o borrada sale de ella. Las de una bóveda cifrada no se apuntan nunca.
- **Favoritos en el orden que quieras**: se arrastran a su sitio en la barra lateral, o se mueven con «Mover arriba» y
  «Mover abajo» de su menú contextual. Los nueve primeros se abren con ⌃1…⌃9, también desde el menú Ir.
- **Abrir con… y volver a subir.** Un archivo se abre en cualquier aplicación del Mac desde una copia privada, que
  iCloudy vigila: al guardar, una barra sobre el pie ofrece «Subir cambios» (o los sube solos, con el ajuste nuevo de
  General). La subida pasa por la cola de siempre, con su comprobación. Si alguien cambió el archivo en la nube
  mientras tanto, no se sobrescribe: tus cambios se suben al lado como «Nombre (mi versión)» y los siguientes van a
  esa copia. Se deja de vigilar al cerrar la aplicación o con «Dejar de vigilar».
- **Inspector (⌘I)**, un panel al lado de la lista con lo que se sabe de la selección: tipo, tamaño, fecha, cuenta,
  ruta, la suma de comprobación y su algoritmo, si hay copia en este Mac o sin conexión, si está abierto en otra
  aplicación, cuántas versiones guarda el proveedor y cuántos enlaces públicos tiene, donde se pueden consultar. Con
  botones para copiar la ruta o el enlace, mostrar la copia local y abrirlo. Con varios elementos, suma el total.
- **Vista en columnas**, la tercera junto a la lista y los iconos: una columna por carpeta desde el principio de la
  cuenta, y la carpeta seleccionada enseña lo que tiene en la siguiente, como en el Finder. ← y → pasan de una columna
  a otra, ↑ y ↓ recorren la abierta e Intro abre. Un archivo seleccionado muestra su ficha en la última columna.
- **La vista previa se acerca a Vista Rápida**: pantalla completa, botón de compartir, «Abrir con» (que abre la copia
  vigilada de arriba) y, en las imágenes, zoom por pasos (⌘+, ⌘-, ⌘0 para ajustar) y giro a izquierda y derecha. ⌘Y
  abre y cierra la vista previa de lo seleccionado, como en el Finder.
- **Las teclas del Finder**: ⌘D duplica en la misma carpeta (copia en el servidor, en Google Drive, Mega y la demo;
  en los demás el menú dice por qué no), ⇧⌘N crea una carpeta, ⌘E bloquea la bóveda abierta o desconecta el volumen,
  tras preguntar. «Añadir cuenta…» pasa a ⌥⌘N. Y escribir las primeras letras de un nombre lo selecciona, en la
  lista, los iconos y las columnas.
- **Accesibilidad**: las nubes de la barra lateral se alcanzan con el teclado (↑ y ↓ las recorren, Intro o Espacio
  abren), igual que los favoritos y las recientes. VoiceOver lee el estado de cada fila (copia local, sin conexión,
  favorito), las migas dicen cuál es la carpeta actual, el campo de filtro su contenido, el espacio de cada nube su
  porcentaje y cada transferencia qué va adónde y cuánto lleva. Con «Reducir movimiento» las animaciones de la
  ventana se quitan, y con «Aumentar contraste» las migas, el campo y la fila elegida ganan borde.
- **Liberar espacio en el Mac sin tocar la nube.** En el buscador de duplicados, «Marcar las copias de este Mac» marca
  los archivos del Mac cuyo contenido ya está, confirmado por su suma, en una cuenta en la nube. Van a la Papelera del
  Mac; la copia de la nube no se toca. Una cuenta de disco o de iCloud Drive no cuenta como nube para esto.

### Transferencias y sincronización

- **Espejo de descarga, de la nube al Mac.** «Mantener una copia en una carpeta del Mac…» deja una carpeta como copia
  de una de la nube: lo nuevo y lo cambiado allí se baja por la cola, comprobado por tamaño y suma como cualquier
  descarga, con su informe; lo que cambies aquí se deja como está. Se pregunta a la nube cada cinco minutos o según
  su programación.
- **Espejo exacto**, en los dos sentidos de un sentido: lo que borres en el origen va a la papelera del destino. Solo
  lo que puso allí el propio reflejo y nadie cambió después; el freno de borrados masivos se aplica igual que en la
  sincronización bidireccional y «Cambios pendientes» enseña cada elemento que iría a la papelera.
- **Política de conflictos por reflejo**: conservar las dos versiones (lo de siempre en ambos sentidos), gana la más
  reciente, gana la del Mac, gana la de la nube o preguntar (lo de siempre en un sentido). En ambos sentidos,
  «preguntar» deja el archivo quieto hasta que eliges en «Cambios pendientes»; la versión que pierde en el Mac va a
  la Papelera.
- **Filtros**: las exclusiones entienden `!` como en gitignore («*.log» y luego «!importante.log»), y cada reflejo
  puede dejar fuera archivos por tamaño mínimo o máximo y por fecha (solo lo de los últimos N días, o nada de lo
  modificado hace menos de unos minutos). Lo filtrado aparece en «Cambios pendientes» y no se borra en ningún lado.
- **Comparar por suma de verificación**: un archivo con otra fecha pero el mismo contenido no se vuelve a copiar ni
  cuenta como conflicto, donde el proveedor da suma. Y una **verificación** a petición o cada día o semana que mira
  todo lo reflejado en los dos lados; en un sentido, lo que falte o no coincida se vuelve a copiar.
- **No subir lo que ya está**: con la opción puesta, un archivo que el destino ya tiene con el mismo nombre, tamaño y
  suma no se vuelve a enviar; entre dos nubes basta con comparar las dos sumas, sin descargar nada.
- **Trabajos guardados**: una transferencia con nombre (orígenes del Mac o de la nube, un destino y sus opciones:
  conflictos, filtros, verificar al terminar, llevar los borrados, no repetir lo idéntico) que se vuelve a lanzar desde
  la ventana «Trabajos guardados», desde la barra de menús o con su propia programación. Cada pasada es una tanda de la
  cola, con plan, informe, «Reintentar solo lo pendiente», «Verificar lo copiado» e historial. También desde Atajos
  («Ejecutar un trabajo guardado») y desde la línea de órdenes: `icloudy jobs` los lista antes que los reflejos e
  `icloudy jobs run <nombre>` los pone en la cola.
- **Programación por reflejo y por trabajo**, cada cierto tiempo o cada día a una hora, además del horario general;
  lo que toca mientras la cola está retenida (fuera de horario, sin red o en una red cara) espera a que se pueda.
- **Límite de velocidad por cuenta**, de subida y de bajada, que se suma al de toda la cola. También frena las
  sincronizaciones en ambos sentidos, que antes no pasaban por ningún límite.
- **Gráficas**: la velocidad de los dos últimos minutos en el panel de transferencias y lo transferido cada día en el
  historial, con Swift Charts.
- **Sincronizar dos carpetas de nubes (experimental)**: dos carpetas, de la misma cuenta o de dos, se mantienen
  iguales en los dos sentidos con la misma línea base, papelera y freno que la sincronización con el Mac. Cada archivo
  pasa entero por el Mac; si se corta, se vuelve a copiar entero, y la pasada no tiene informe por archivo.

### Robustez

- **La ventana ya no se traba guardando ni leyendo.** La cola, los reflejos, las copias sin conexión y locales, el
  índice de Spotlight y el historial se escriben en segundo plano, en orden y sin escrituras repetidas. Las
  respuestas grandes (una página de mil archivos, el árbol de pCloud o de Mega) se leen fuera del hilo principal.
- **El archivo de la cola deja de crecer sin límite**: el panel conserva las 300 transferencias terminadas más
  recientes, y el historial, todas. Antes guardaba cada pasada de cada reflejo con su informe completo.
- **Cada vista se redibuja solo por lo que muestra.** El modelo de la app pasa a Observation: antes, cualquier cambio
  (una cuota que llega, una transferencia que avanza) redibujaba las 24 vistas que lo miraban. De paso, olvidar una
  copia local ya quita su marca al momento.
- **Swift 6**: la app, la librería y la extensión del Finder compilan en el modo de lenguaje Swift 6, con la
  comprobación completa de carreras de datos.
- **Singular y plural** en castellano y en inglés para los recuentos que pueden ser uno: «1 seleccionado», «1
  conflicto», «Queda 1 por transferir», en lugar de «1 seleccionados». Las reglas viven en `.stringsdict`, generados
  con `scripts/make-plurals.py`.

### Correcciones de la revisión

Lo que encontró la revisión del 5 de noviembre (`docs/REVISION-2026-11-05.md`), salvo lo que es de arquitectura.

- **Google Drive ve las unidades compartidas desde una cuenta personal.** Cada llamada lleva `supportsAllDrives` y los
  listados y búsquedas, `includeItemsFromAllDrives`: una carpeta de una unidad compartida que alguien te comparte
  aparece en «Compartido conmigo» y se abre, en lugar de faltar o dar 404 al entrar.
- **Una descarga SFTP larga ya no se queda parada tras la renovación de claves** que OpenSSH pide cada hora: la
  ampliación de ventana que salía en mitad del intercambio, y que el servidor descartaba, espera ahora a `NEWKEYS`.
- **La cola no se pierde entera por un punto de reanudación que no entiende**: las subidas a medias que escribió una
  versión más nueva se descartan solas, como ya pasaba con las descargas.
- **WebDAV reintenta**: un 429 o el 503 de un Nextcloud en mantenimiento se esperan, respetando `Retry-After`, en
  lugar de fallar a la primera. Solo se repite lo que se puede repetir sin efectos dobles.
- **La papelera propia de OneDrive avisa si no se pudo apuntar** lo enviado, en vez de callarlo; y si su archivo no se
  puede leer, se aparta en lugar de sobrescribirse con una lista vacía.
- **`Retry-After` en forma de fecha** se entiende, y la espera máxima sube de 30 a 120 segundos: Box y Graph piden a
  menudo uno o dos minutos, y volver antes era encontrarse otra vez la negativa. Los cinco lectores de la cabecera son
  ahora uno.
- **Un bloque que falla ya no tira la subida.** Un 5xx, un 429 o una conexión cortada en mitad de un bloque de Google,
  OneDrive, Dropbox, Box o de los servidores de almacenamiento de Mega se espera y se repite; en Google y OneDrive,
  preguntando antes cuánto llegó y enviando solo lo que falta. Antes la sesión se perdía y la cola empezaba el archivo
  otra vez desde su punto de control. Google y OneDrive comparten ahora el mismo bucle de subida.
- **SFTP y FTP suben con un nombre provisional** (`.nombre.icloudy-part`) y lo renombran al terminar: una caída ya no
  deja un archivo cortado con el nombre definitivo. Si falla, el provisional se borra cuando la conexión lo permite.
- **La papelera de Dropbox se recorre carpeta a carpeta**, como en dropbox.com: lo borrado en cada carpeta y las
  carpetas por las que seguir. Antes cada visita listaba la cuenta entera, archivo a archivo.
- **La búsqueda de pCloud reutiliza el árbol cinco minutos**, como la de Mega, en vez de bajarlo entero en cada
  consulta; cualquier cambio hecho desde iCloudy lo descarta.
- **Un listado que repite la misma página se corta** en lugar de pedirla para siempre.
- **El README dice la verdad**: sin recuentos de pruebas fijos, `swift run iCloudyMain`, Automator solo a través de
  «Ejecutar atajo», la extensión del Finder en «En camino» porque nunca se ha cargado, qué indexa Spotlight y qué
  papeleras se pueden restaurar.

### Seguridad

- **pCloud ya no puede conectar en silencio la cuenta de otro.** pCloud no devuelve el `state` de OAuth, así que una
  página cualquiera podía mandar al puerto local un código de su propia cuenta. Ahora solo vale la primera vuelta sin
  `state`, en los cinco minutos siguientes a abrir el navegador, y antes de guardar nada se te pregunta si la cuenta
  que ha vuelto (con su correo) es la tuya. Google, Microsoft, Dropbox y Box siguen exigiendo `state`.
- **SFTP enseña la huella del servidor la primera vez** y no envía la contraseña ni la firma de la clave hasta que la
  aceptas. La clave aceptada pasa al Llavero; la que guardaban en `accounts.json` las cuentas anteriores se mueve allí
  en la primera conexión, y desde entonces manda el Llavero.
- **Intercambio estricto de claves SSH** (`kex-strict-c-v00@openssh.com`, contra Terrapin): se anuncia, se rechaza
  cualquier paquete ajeno al primer intercambio y los contadores vuelven a cero tras cada `NEWKEYS` cuando el servidor
  también lo admite. Además: claves RSA de servidor de al menos 2048 bits y relleno mínimo de cuatro bytes.
- **Una contraseña SSH rechazada no se vuelve a probar.** Si el servidor la rechaza por el método `password`, iCloudy
  ya no la repite por `keyboard-interactive`: solo sumaba otro fallo a la cuenta y, con el PAM de macOS, se quedaba
  esperando hasta agotar el tiempo en lugar de decir que la contraseña no vale.
- **Las claves RSA del usuario firman con Security.framework**, con la clave PKCS#1 completa y sus parámetros CRT, en
  lugar de con la aritmética propia de Mega, cuyo tiempo dependía del exponente.
- **keyboard-interactive** solo contesta con la contraseña a un aviso oculto que la pide, y una vez. Un segundo factor
  se rechaza con un mensaje claro en vez de recibir la contraseña.
- **El segundo factor de Mega se pide cuando Mega lo pide**, en un campo propio, en lugar de adivinarlo de «contraseña,
  espacio y seis cifras», que rompía cualquier contraseña que acabase así.
- **FTPS explícito** lleva el nombre del servidor en las opciones de cada conexión y lo comprueba de forma explícita
  contra el certificado, también cuando es una dirección IP. Antes salía de una tabla compartida que no se vaciaba y
  que, con dos sesiones a la vez, podía darle a una el nombre de la otra.
- **`SECURITY.md`** explica qué criptografía es del sistema y cuál está escrita aquí, y cómo avisar de un fallo. Se
  añaden los vectores oficiales que faltaban: el resto de ejemplos del RFC 3394, el último del RFC 4493 y los de
  regresión de OpenBSD para bcrypt_pbkdf.
- Un **servidor SSH falso** en las pruebas ejercita todo lo anterior sin red.

### Arquitectura

- **Los favoritos ya no se pierden si su archivo se estropea.** Antes, un `favorites.json` ilegible empezaba con la
  lista vacía y la primera estrella la escribía encima de todos los demás; ahora se aparta como `.corrupt-<fecha>` y
  se avisa, como ya hacía la lista sin conexión. Todos los cambios de favoritos pasan por un único `FavoritesStore`
  y se guardan en segundo plano.
- **Menos tirones mientras se transfiere.** La cola ya no espera en el hilo principal a que se escriba su archivo
  tras cada cambio de estado (un árbol de F carpetas eran al menos 2F escrituras síncronas), y cada almacén se
  escribe en su propia cola, así que uno grande no retrasa a los demás.
- **Las sincronizaciones bidireccionales dejan de reescribir todos los reflejos tras cada paso.** Cada reflejo tiene
  su archivo y su línea base se guarda cada dos segundos y al terminar. El `mirrors.json` de versiones anteriores se
  migra solo y se conserva como `mirrors.json.migrated`.
- **Las insignias de las filas ya no se redibujan con cada bloque transferido** ni cuando llega una cuota: la cola,
  las cuotas y las copias locales y sin conexión usan Observation y cada fila depende solo de lo que muestra.
- **La demo es un proveedor como los demás**, así que pasa por los mismos puntos de control de subida y las mismas
  comprobaciones de descarga, en lugar de un camino aparte con 34 excepciones.
- Por dentro: las cuentas y su escritura en el Llavero tienen un solo dueño (`AccountDirectory`); el ciclo de vida de
  O2 sale del modelo a `O2SessionKeeper`, con pruebas sobre un reloj simulado; las 27 hojas y alertas viven en
  `model.ui`; los tres recorridos de la cola son uno (`TransferWalker`); las capacidades de cada proveedor están en
  una sola tabla, sin cuatro indicadores muertos; los errores tienen clase (`CloudError.kind`); cada almacén JSON
  lleva `schemaVersion`; y las pruebas dicen que lo son en lugar de que la app lo adivine buscando `XCTestCase`.
  Todo se describe en [ARQUITECTURA.md](docs/ARQUITECTURA.md).

## 0.7.0 — 12 de octubre de 2026

El Llavero deja de preguntar por cada nube, una tanda de mejoras para el uso diario y lo que le faltaba a cada
proveedor. 835 pruebas, en verde también en GitHub Actions, y ningún aviso al compilar, tampoco con la comprobación
estricta de concurrencia. Lo nuevo se ha probado con respuestas simuladas, no contra cuentas reales; las claves SSH,
con claves reales de `ssh-keygen`.

- **Las nubes de la barra lateral se pueden arrastrar** para ordenarlas. Cada fila era un botón, y en macOS un botón
  se queda el ratón desde que se pulsa: el arrastre nunca empezaba y solo funcionaban «Mover arriba» y «Mover abajo».

### Llavero

- **El Llavero pregunta como mucho una vez por compilación**, no una por cada nube conectada. Todo lo que iCloudy
  guarda allí va ahora en un único elemento, que se lee una vez por ejecución. La causa estaba mal medida: el
  certificado local no basta, porque sin Team ID el llavero ata cada elemento al `cdhash` exacto de la compilación
  que lo creó. Con un certificado Apple Development (gratis con un Apple ID) no pregunta nunca —
  [OAUTH.md](docs/OAUTH.md#firma-local-para-desarrollo).
- Los elementos antiguos se mueven solos la primera vez que se leen: esa vez preguntan cada uno, por última vez.

### Uso diario

- **Miniaturas** de fotos, vídeos y PDF en la vista de iconos, dibujadas por Google Drive, OneDrive, Dropbox, Box y
  pCloud, y por Quick Look en los volúmenes. Se guardan en el Mac, se piden de cuatro en cuatro y se apagan en Ajustes.
- **Arrastrar al Finder**: un archivo soltado en el Finder, el Escritorio u otra app se descarga en ese momento, no al
  empezar a arrastrar. Los documentos de Google salen como Word, Excel o PowerPoint. Arrastrar al otro panel ya no
  exige tener la ventana partida.
- **Notificaciones** al terminar cada tanda de transferencias, con cuántas han ido bien y cuántas no, solo si iCloudy
  no está delante. Los reflejos no avisan.
- **Deshacer y rehacer** (⌘Z, ⇧⌘Z) renombrar, mover dentro de una cuenta y enviar a la papelera en Drive, Box,
  pCloud y Mega, donde la papelera devuelve el elemento por su id.
- **Renombrar en lote**: reemplazar texto, añadir antes o después, o numerar, con vista previa de cada nombre y la
  extensión intacta. Comprueba choques antes de enviar nada y resuelve los intercambios de nombre en dos pasos.
- **Ordenar por tipo**, y **flechas en la vista de iconos**: se mueven como en el Finder, ⇧ amplía la selección e
  Intro abre.
- **Abrir al iniciar sesión** y **sin icono en el Dock**, quedándose en la barra de menús.
- **Búsquedas guardadas**, con su texto y sus filtros, también en el menú de la barra de menús. Y **búsqueda en
  WebDAV, Nextcloud, FTP, SFTP y O2**, que no tienen la suya: iCloudy recorre las carpetas de cuarenta en cuarenta y
  «Cargar más» sigue por donde iba. En pCloud basta un listado recursivo.
- **Atajos**: listar una carpeta, descargar un archivo, crear un enlace público y copiar entre nubes, nombrando cada
  cosa por su cuenta y su ruta.

### Huecos por nube

- **SFTP con clave privada**: Ed25519, ECDSA (P-256, P-384, P-521) y RSA en el formato de OpenSSH, con frase o sin
  ella. La frase se descifra con `bcrypt_pbkdf` propio, comprobado contra el vector de OpenBSD y contra claves de
  `ssh-keygen`. La clave vive en el Llavero y solo firma; si el servidor la rechaza y hay contraseña, se usa esta.
- **pCloud**: versiones (listar, leer y restaurar revisiones) y gestión de enlaces públicos, por elemento y de toda
  la cuenta.
- **Nextcloud**: papelera navegable, con restaurar, eliminar definitivamente y vaciar. Borrar en Nextcloud ya no se
  anuncia como definitivo.
- **OneDrive**: papelera con lo eliminado desde iCloudy en los últimos 30 días, restaurable en cuentas personales.
  Graph no deja a otras apps ver la papelera entera, y la pestaña lo dice.
- **S3**: credenciales temporales con token de sesión (también en los enlaces prefirmados), importación de perfiles
  de `~/.aws` y versiones de objetos en buckets con control de versiones: listar, leer, restaurar y borrar.
- **Mega**: las subidas se reanudan desde el último trozo confirmado en lugar de empezar de cero.
- **Proton Drive** sigue fuera: no tiene API pública, necesita OpenPGP y SRP propios, y no se añadirá sin poder
  probarlo contra cuentas reales.

## 0.6.1 — 1 de octubre de 2026

Correcciones que sacó a la luz la primera ejecución de la integración continua, en un Mac con otro idioma y otra
versión de Swift. 792 pruebas, en verde también en GitHub Actions.

- Los códigos de error salen tal cual: en un sistema en inglés decían «TLS -9,807» o «code 1,234», porque el número
  se formateaba con separador de miles. Afectaba a FTP, pCloud y el Llavero.
- Compila con Swift 6.1 y 6.2 (Xcode 16 y 26): una frase traducible de SFTP y dos expresiones de Mega y de las
  pestañas que esos compiladores no resolvían a tiempo.
- La integración continua usa el Xcode más reciente del equipo de GitHub.

## 0.6.0 — 1 de octubre de 2026

Doce funciones nuevas, dos nubes más y la deuda que quedaba de la auditoría. 792 pruebas, todas en verde salvo las
tres que necesitan un servidor real (SFTP, FTPS y MinIO), y ningún aviso al compilar, tampoco con la comprobación
estricta de concurrencia. Lo nuevo se ha probado con respuestas simuladas, no contra cuentas reales.

### Nubes nuevas

- **pCloud**, por OAuth, con la región de la cuenta, subidas por bloques reanudables, papelera, enlaces públicos y
  verificación con `checksumfile` — [PCLOUD.md](docs/PCLOUD.md).
- **S3 y compatibles** (AWS, Backblaze B2, Wasabi, Cloudflare R2, MinIO, Scaleway, DigitalOcean Spaces), con firma
  SigV4 propia, subidas multiparte reanudables, ETag verificado y enlaces prefirmados temporales — [S3.md](docs/S3.md).

### Funciones

- Pestañas y doble panel, con copiar y mover al otro panel, también entre nubes: el original solo se quita después de
  una copia completa y verificada.
- Cola en paralelo con límites globales y por cuenta, límite de ancho de banda, prioridad, horario permitido y pausa en
  redes caras o limitadas.
- Plan antes de las transferencias grandes, informe archivo por archivo exportable a CSV y JSON, «Reintentar solo lo
  pendiente», «Verificar lo copiado» y «Empezar de cero».
- Descargas verificadas contra el tamaño y la suma del proveedor; QuickXorHash implementado, también para verificar
  las subidas de OneDrive empresarial.
- Copias «Disponible sin conexión» que se mantienen al día dentro de un límite de espacio.
- Historial de versiones en Drive, OneDrive, Dropbox, Box y Nextcloud.
- Gestión de enlaces públicos: caducidad, contraseña, descarga y revocación, por elemento y para toda la cuenta.
- Comparador de carpetas entre nubes o con el Mac, y buscador de duplicados.
- Bóvedas cifradas compatibles con Cryptomator (formato 8) — [CIFRADO.md](docs/CIFRADO.md).
- Exclusiones, pausa y vista previa de cambios en reflejos y sincronización.
- Diagnóstico estructurado de todos los proveedores, sin secretos y exportable — [DIAGNOSTICO.md](docs/DIAGNOSTICO.md).
- Integración continua en GitHub Actions.

### Correcciones

- Mega: la operación RSA del inicio de sesión pasa de unos 5 s a unos 45 ms, y una base más ancha que el módulo ya no
  da un resultado erróneo.
- WebDAV: dos servidores que solo se distinguen por puerto o esquema son dos cuentas, sin renombrar las existentes.
- FTP: `RNFR` y `RNTO` van juntos, y un cambio cuya respuesta se pierde no se repite: se avisa de que el resultado es
  incierto.
- O2: dominios de cookies con frontera, renovación cancelable al desconectar y un almacén de WebKit por cuenta,
  migrando las sesiones existentes.
- Spotlight ordena sus peticiones y retira lo que expulsa; el Dock, Servicios y Atajos esperan a las cuentas en un
  arranque en frío.
- Interfaz en inglés sin restos en castellano, y acciones ofrecidas según el tipo de elemento.
- Los errores de Dropbox dicen lo que pasa en lugar de «HTTP 409».
- Arreglar los permisos de un archivo que no se pudo leer ya no deja su subida bloqueada.
- Errores que se perdían en silencio (Llavero, índices, marcadores de volúmenes, borrados en bóvedas) ahora se dicen.
- Las pruebas ya no leen las cuentas reales del Llavero de quien las ejecuta.
- Google: una cuenta conectada sin marcar la casilla de acceso a Drive en la pantalla de permisos se rechaza al
  conectar, y una que ya lo estaba pide volver a conectarse en vez de fallar en cada carpeta con «Request had
  insufficient authentication scopes».
- Detalle completo en [CORRECCIONES-P3-2026-10-01.md](docs/historial/CORRECCIONES-P3-2026-10-01.md).

## 0.5.0 — 19 de septiembre de 2026

La primera versión numerada. Recoge una auditoría completa de la app y la tanda de correcciones que salió de ella,
proveedor por proveedor. 305 pruebas, todas en verde, sin red: las respuestas de los servidores están simuladas.

### Refactor interno del 20 de septiembre de 2026 (misma versión)

- Implementaciones independientes de las nueve nubes, con su estado y autenticación propios; fachada y contrato comunes.
- Modelos, persistencia, transporte, servicios de cuentas, coordinación y pantallas separados por responsabilidad.
- Pruebas adicionales de aislamiento, compatibilidad de datos y respuestas tardías de cuotas.
- Compilación debug independiente en `dist/debug/iCloudy.app`, manteniendo la versión 0.5.0 y los entitlements de release.
- Detalles y pasos para depurar en [REFACTOR-0.5.0.md](docs/historial/REFACTOR-0.5.0.md).

### O2 Cloud

- La subida y la descarga usan la misma política de sesión que el resto. Antes montaban sus propias peticiones: una
  clave rotada a mitad de una subida perdía el archivo, un `401` no marcaba la cuenta como caducada y las cookies
  renovadas se tiraban.
- La sesión ya no viaja a cualquier servidor. La dirección de descarga puede apuntar a otra flota, y hasta ahora se
  le entregaban las cookies de la cuenta.
- Un toque de mantenimiento que no obtiene respuesta ya no cuenta como hecho, y recuperar la red dispara uno
  inmediato. Antes, un fallo justo al despertar compraba otro cuarto de hora de silencio.
- Las cookies del acceso en Telefónica se guardan junto a la sesión, con su `SameSite`, y se devuelven a la vista
  web antes de renovar. Sin ellas la renovación silenciosa llegaba al SSO como una desconocida y se paraba en la
  página de acceso. Los dominios de los que se recogen están nombrados uno a uno.
- Desconectar borra también el acceso guardado en el contenedor de WebKit, que es con lo que se acuñaban sesiones
  nuevas sin contraseña.
- Renovar conserva la cuenta en lugar de crear una segunda cuando `/profile` responde con otro campo.
- El servidor se puede cambiar desde la ventana de acceso, para los otros operadores que revenden la plataforma.
- El identificador de dispositivo es estable, la raíz es la carpeta sin padre, las páginas se piden mientras traigan
  algo nuevo y nada se sirve desde la caché.

### Mega

- Lo compartido deja de ser inaccesible, las descargas reintentan por trozo y cancelar detiene también la prueba de
  trabajo y el resto del trabajo en curso.

### Google Drive, OneDrive, Dropbox y Box

- Subir a la raíz de una unidad compartida ya no acaba en «Mi unidad», mover dentro de ella deja de dar 404 y la
  búsqueda pide un solo corpus.
- Box compara el resumen que devuelve en lugar de darlo por bueno, y una sesión reanudada vuelve a leer del disco lo
  ya enviado para que el commit lleve el resumen completo.
- Los reintentos respetan el `Retry-After` del proveedor, y un token caducado a mitad de una subida se renueva.

### WebDAV, FTP y volúmenes

- Reemplazar un archivo en un volumen ya no destruye el original cuando la copia falla.
- La conexión de control de FTP se reabre sola, las operaciones sobre una sesión van de una en una y un salto de
  línea en un nombre no llega nunca al servidor.
- Las credenciales escritas dentro de la dirección se extraen antes de guardarla.

### Cola, persistencia e interfaz

- Sin red las transferencias esperan en vez de fallar, y nada queda a medias en disco.
- Las acciones actúan solo sobre lo que el filtro deja a la vista, y dejan de ofrecerse donde no llevan a ninguna
  parte.
- La traducción al inglés vuelve a estar completa.
- El Finder ya entrega los archivos soltados sobre el icono del Dock.
