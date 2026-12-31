<div align="center">

# ☁️ iCloudy

### Todas tus nubes, en una sola ventana del Mac

**Google Drive · OneDrive · Dropbox · Box · pCloud · S3 · Mega · Telegram · Nextcloud · Synology · SFTP · FTP · SMB**

[![versión](https://img.shields.io/badge/versión-0.9.0-6f9dff?style=flat-square)](https://github.com/ruvelro/iCloudy/releases)
[![macOS](https://img.shields.io/badge/macOS-14%2B-000000?style=flat-square&logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-6-F05138?style=flat-square&logo=swift&logoColor=white)](https://swift.org)
[![SwiftUI](https://img.shields.io/badge/SwiftUI-nativo-0071e3?style=flat-square)](https://developer.apple.com/xcode/swiftui/)
[![tests](https://img.shields.io/badge/tests-swift%20test-43c463?style=flat-square)](Tests)
[![licencia](https://img.shields.io/badge/licencia-GPL--3.0-8a7ee0?style=flat-square)](LICENSE)

</div>

<br>

![El explorador de iCloudy](docs/images/explorador.png)

<br>

## Qué es

iCloudy es un explorador de archivos nativo para macOS que pone **todas tus nubes en la misma ventana**. Conectas
las cuentas que uses y las recorres como si fueran carpetas del Mac: navegar, buscar, previsualizar, subir, bajar
y mover archivos de una nube a otra.

No hay servidor intermedio. Tu Mac habla directamente con cada proveedor, y **nada pasa por ningún sistema de
terceros**. Tampoco sincroniza tu disco entero a tus espaldas: solo se descarga lo que tú eliges.

> [!NOTE]
> **Versión 0.9** — La base es sólida y está probada, y ya hay paquetes de cada versión, aunque sin firmar mientras no haya cuenta de desarrollador de Apple. Los proveedores marcados
> como experimentales, y los nuevos de esta versión, no se han probado aún contra cuentas reales y pueden romperse sin aviso. Léete [estado y hoja de ruta](#-estado-y-hoja-de-ruta) antes de
> confiarle nada importante.

<br>

## ☁️ Nubes compatibles

| Nube | Acceso | Buscar | Enlaces | Personas | Papelera | Verificación | Estado |
|---|---|:-:|:-:|:-:|:-:|:-:|---|
| **Google Drive** | OAuth + PKCE | ✅ | ✅ | ✅ | ✅⁵ | MD5 | Estable |
| **OneDrive** | OAuth + PKCE | ✅ | ✅ | ✅ | ✅⁵ | SHA-256 / SHA-1 | Estable |
| **Dropbox** | OAuth + PKCE | ✅ | ✅ | ✅ | ✅⁵ | `content_hash` | Estable |
| **Box** | OAuth + PKCE | ✅ | ✅ | ✅ | ✅⁵ | SHA-1 | Estable |
| **WebDAV** | Usuario y contraseña | ✅¹⁴ | ✅¹ | ✅¹ | ✅⁹ | — | Estable |
| **Volúmenes y carpetas** | Carpeta del Mac | ✅ | — | — | ✅² | — | Estable |
| **SFTP** | Contraseña o clave SSH | ✅⁸ | — | — | — | — | Estable |
| **FTP / FTPS** | Usuario y contraseña | ✅⁸ | — | — | — | — | Estable |
| **Mega** | Correo y contraseña | ✅ | ✅⁴ | — | ✅⁵ | MAC propio³ | 🧪 Experimental |
| **O2 Cloud** | Sesión de Mi O2 | ✅⁸ | — | — | ✅ | — | 🧪 Experimental |
| **Telegram** | Bot propio y canal privado | ✅ | — | — | ✅¹² | SHA-256¹³ | 🧪 Experimental |
| **pCloud** | OAuth | ✅⁸ | ✅ | — | ✅ | SHA-256 / SHA-1 | 🆕 Nuevo |
| **S3 y compatibles**⁶ | Clave de acceso, STS o perfil de `~/.aws` | Prefijo | Temporales⁷ | — | — | MD5 (ETag) | 🆕 Nuevo |
| **Azure Blob Storage** | Clave de la cuenta o token SAS | Prefijo | Temporales (SAS)⁷ | — | — | MD5 (`Content-MD5`) | 🆕 Sin probar con cuentas reales |
| **iCloud Drive**¹⁰ | Carpeta del Mac | ✅ | — | — | ✅² | — | 🆕 Sin probar con cuentas reales |
| **Más servidores**¹¹ | Según el protocolo | Según el protocolo | — | — | — | — | 🆕 Presets, sin probar con cuentas reales |

<sub>
¹ Enlaces públicos y compartir con personas en Nextcloud y ownCloud, activando la API OCS al conectar.
² Papelera real y reversible del sistema, vía <code>trashItem</code>.
³ Cifrado de extremo a extremo: cada descarga se verifica contra el resumen que lleva dentro la clave del archivo.
<br>⁴ En Mega, enlaces de archivo. Una carpeta se comparte con una clave aparte que iCloudy todavía no sabe crear, y lo dice.
<br>⁵ Papelera navegable (restaurar, eliminar definitivamente, vaciar) en Drive, Box y Mega; en Dropbox se listan y restauran archivos, y el vaciado depende de la cuenta. En OneDrive se lista lo eliminado desde iCloudy en los últimos 30 días y se restaura (cuentas personales): Graph no deja ver la papelera entera. O2 y los volúmenes borran sin listar su papelera. pCloud lista, restaura y vacía la suya.
<br>⁶ Amazon S3, Backblaze B2, Wasabi, Cloudflare R2, Storj, iDrive e2, MinIO, Scaleway y DigitalOcean Spaces, con firma SigV4 propia y subidas multiparte reanudables — [guía](docs/S3.md).
<br>⁷ URL prefirmadas de una hora, un día o siete días, solo de archivos.
<br>⁹ En Nextcloud: la papelera se lista, se restaura, se purga y se vacía. WebDAV a secas no tiene.
<br>⁸ Por nombre. El proveedor no tiene búsqueda propia: iCloudy recorre las carpetas (pCloud, con un solo listado recursivo).
<br>¹⁰ La carpeta de iCloud Drive de este Mac, con el estado de cada archivo (solo en iCloud, bajando, descargado, subiendo), descarga bajo demanda y «Quitar la descarga». Sin cuota: macOS no deja leer la del plan.
<br>¹¹ Hetzner Storage Box (SFTP y WebDAV), Koofr, Yandex Disk, kDrive, HiDrive, Fastmail Files, Seafile, ownCloud Infinite Scale y Nextcloud (con inicio de sesión en el navegador), más Storj e iDrive e2 en S3: dirección, puerto y ruta ya puestos sobre los proveedores WebDAV, SFTP y S3. Azure, en su [guía](docs/AZURE.md).
<br>¹² En Telegram no se borra nunca un mensaje: la papelera deja de listar el archivo y sus trozos siguen en el canal, a la vista desde la app de Telegram.
<br>¹³ Telegram no informa de ninguna suma. La huella es la que calcula iCloudy sobre los bytes que envía, y la descarga se comprueba contra ella.
<br>¹⁴ En el servidor, con `SEARCH` (DASL), en Nextcloud y en los servidores WebDAV que lo anuncian: una sola petición en lugar de recorrer las carpetas. Si el servidor la rechaza (ownCloud, por ejemplo), iCloudy recorre las carpetas como en ⁸.
</sub>

**SFTP** cubre cualquier servidor SSH y la mayoría de NAS, cifrado y con la clave del servidor comprobada en cada sesión. **WebDAV** cubre Nextcloud, ownCloud, Synology y casi cualquier NAS. **Volúmenes** cubre SMB, AFP, NFS, discos
externos y cualquier carpeta del Mac: iCloudy no implementa SMB, lo monta macOS y tú eliges la carpeta una vez.

<br>

## ✨ Lo que hace

### 🔍 Buscar en todas las nubes a la vez

Una búsqueda, todas las cuentas. Con filtros por cuenta, tipo, fecha y tamaño, resultados que van llegando según
responde cada proveedor y errores independientes: que Dropbox falle no te deja sin los resultados de Drive.

![Búsqueda global](docs/images/busqueda.png)

### 📤 Transferencias que no se pierden

- **Subidas por bloques y reanudables**, sin cargar el archivo entero en memoria.
- **Verificación de integridad real**: el hash se calcula sobre los mismos bloques que se envían y se compara con el
  que devuelve el proveedor. Si no coincide, la transferencia falla y te avisa.
- **Nube a nube**: copia archivos o carpetas enteras de una cuenta a otra. Se descarga a una carpeta temporal
  privada, se sube verificado y se borra. No queda nada en el Mac.
- **Cola persistente**: sobrevive al cierre de la app, se pausa sola cuando se cae la red y se reanuda cuando vuelve.
- **El cajón va por pestañas**: En curso, Finalizadas, Error e Historial. Cada una se limpia por su cuenta, y ni las
  fallidas de ayer ni lo que ya terminó tapan lo que está subiendo ahora.

![Panel de transferencias](docs/images/transferencias.png)

### ⭐ Nubes y favoritos, sin scroll

La barra lateral se parte en dos. En **Nubes** están las cuentas, cada una con su icono y con el espacio dibujado
como gráfico o como barra, a elegir en Ajustes. En **Favoritos** están las cosas que marcas, y cada una lleva el
icono de la nube donde vive: con seis cuentas conectadas, saber de cuál es un favorito importa más que volver a ver
una estrella.

![Favoritos en la barra lateral](docs/images/favoritos.png)

### 👀 Ver antes de bajar

Vista previa con la barra espaciadora: PDF, imágenes, texto y código, audio, vídeo, documentos de Office e iWork vía
Quick Look, y Google Docs, Sheets y Slides exportados al vuelo. Todo en solo lectura, con descarga temporal
cancelable y limpieza al cerrar. El audio y el vídeo de Drive, OneDrive, Dropbox, Box, S3, Azure, WebDAV, pCloud y
SFTP empiezan a sonar sin esperar a la descarga: se leen por partes mientras se reproducen, sin copia en el Mac.

### 🗂️ Y además

|  |  |
|---|---|
| **Nube o Mac, de un vistazo** | Cada archivo dice si solo está en la nube, si tienes copia en el Mac o si esa copia se ha quedado atrás. |
| **Reflejos y sincronización** | Una carpeta del Mac subida y al día, o una de la nube copiada y al día en el Mac; en un sentido, con borrados a la papelera del destino solo si eliges «espejo exacto»; o en ambos sentidos, con línea base por archivo y papelera a cada lado. Política de conflictos por reflejo (las dos versiones, la más reciente, la del Mac, la de la nube o preguntar), exclusiones con `!`, filtros por tamaño y fecha, comparación por suma donde el proveedor la da, verificación periódica, programación propia y un freno que pregunta antes de borrar la mayor parte de un lado. Entre dos carpetas de nubes, en ambos sentidos: **experimental** (cada archivo pasa entero por el Mac, sin reanudar ni informe por archivo). |
| **Modo sin conexión** | Se detecta la caída, se pausan las transferencias con el motivo a la vista y se sigue mostrando el último listado conocido. |
| **Personalización por cuenta** | Alias, ocho colores e iconos propios, para distinguir la cuenta del trabajo de la de casa de un golpe de vista. |
| **Iconos por tipo de archivo** | Un PDF es rojo, una hoja de cálculo verde, un vídeo índigo. El ojo encuentra el archivo antes de que el cerebro lea el nombre. |
| **Espacio de verdad** | Gráfico circular o barra, a tu gusto, con el desglose por cuenta: archivos, papelera y —en Google— el resto de servicios. Si el proveedor no da cuota, no se inventa un porcentaje. |
| **Integrado en macOS** | Icono en la barra de menús, «Subir a iCloudy» en el menú Servicios, soltar en el Dock, Spotlight y Atajos (también desde Automator, con «Ejecutar atajo»). |
| **Unidades compartidas** | Unidades compartidas de Google y bibliotecas de SharePoint, sin volver a iniciar sesión. |
| **En dos idiomas** | Castellano e inglés, y añadir otro es soltar un `.lproj`. |
| **Bienvenida guiada** | Sin ninguna cuenta, la ventana enseña cada tipo de nube agrupado (personales, servidores y NAS, almacenamiento, experimentales), los servidores con la dirección ya puesta y la demo; tras la primera cuenta, tres ideas para seguir. |
| **Bloquear iCloudy** | Opcional: Touch ID o la contraseña del Mac al abrir, tras un rato sin uso o al bloquear la pantalla. Bloqueada, la ventana y el menú no enseñan archivos ni cuentas y los enlaces, Atajos, AppleScript, Servicios y la línea de órdenes esperan; las transferencias siguen. |

### 🆕 Nuevo en la 0.6

|  |  |
|---|---|
| **Pestañas y doble panel** | Varias ubicaciones abiertas en la misma ventana (⌘T, ⌘W, ⌘1…⌘9) y dos paneles lado a lado (⇧⌘D): F5 copia al otro panel y F6 mueve, también entre nubes distintas, quitando el original solo después de una copia verificada. |
| **Cola en paralelo** | Varias transferencias a la vez, con límite global y por cuenta, límite de ancho de banda de subida y de bajada para toda la cola y para cada cuenta, prioridad, horario permitido, pausa en redes caras o limitadas y una gráfica de la velocidad. |
| **Trabajos guardados** | Transferencias con nombre que se repiten desde su ventana, la barra de menús o a una hora: orígenes del Mac o de la nube, un destino, política de conflictos, filtros, no repetir lo que ya está con la misma suma, verificar al terminar y, si se pide, llevar los borrados a la papelera del destino. Cada pasada va a la cola con su informe y su historial. |
| **Plan e informe** | Antes de una transferencia grande, cuántos archivos y bytes son, el espacio que hace falta y los conflictos que ya existen. Al acabar, un informe archivo por archivo, exportable a CSV o JSON, con «Reintentar solo lo pendiente» y «Verificar lo copiado». |
| **Descargas verificadas** | Cada descarga se comprueba contra el tamaño y la suma del proveedor (MD5, QuickXorHash, `content_hash`, SHA-1) antes de dejarla en su sitio. Si el archivo cambió mientras bajaba, se vuelve a pedir; si llegó dañado, no queda nada. |
| **Descargas que se reanudan** | En Drive, OneDrive, Dropbox, Box, S3, Azure, WebDAV, pCloud y SFTP, un corte, un error del servidor o una transferencia en pausa siguen desde el último byte recibido, también tras cerrar la app, comprobando que es la misma versión del archivo. La suma se comprueba sobre el archivo entero. |
| **Disponible sin conexión** | Archivos y carpetas marcados se guardan en el Mac y se mantienen al día, dentro del espacio que elijas. |
| **Versiones** | Historial de versiones en Drive, OneDrive, Dropbox, Box, Nextcloud, pCloud y S3: ver, descargar, restaurar y borrar. |
| **Enlaces públicos** | Ver, crear con caducidad o contraseña y revocar enlaces, por elemento o para toda la cuenta. |
| **Comparar y duplicados** | Compara dos carpetas de cualquier nube o del Mac por nombre, tamaño y suma, y busca archivos repetidos entre cuentas para liberar espacio. Nunca borra solo. |
| **Bóvedas cifradas** | Cifrado en el Mac compatible con Cryptomator (formato 8): nombres y contenidos cifrados en cualquier nube — [cómo funciona](docs/CIFRADO.md). |
| **Exclusiones en reflejos** | Patrones al estilo de gitignore, ocultos, paquetes y basura del sistema fuera de los reflejos y la sincronización; pausa y vista previa de los cambios pendientes. |
| **Diagnóstico** | Registro estructurado de todos los proveedores, sin secretos, con vista previa de lo que se exporta — [detalles](docs/DIAGNOSTICO.md). |

### 🆕 Nuevo en el uso diario

|  |  |
|---|---|
| **Miniaturas** | Fotos, vídeos y PDF con su imagen en la vista de iconos, en Drive, OneDrive, Dropbox, Box, pCloud y los volúmenes. |
| **Arrastrar al Finder** | Suelta un archivo en el Finder o en cualquier app y se descarga al soltarlo. |
| **Deshacer** | ⌘Z para renombrar, mover y enviar a la papelera, donde el proveedor lo permite. |
| **Renombrar en lote** | Reemplazar, añadir o numerar, viendo cada nombre antes de aplicarlo. |
| **Búsquedas guardadas** | Y búsqueda también en WebDAV, Nextcloud, FTP, SFTP, O2 y pCloud. |
| **Notificaciones, inicio de sesión y Dock** | Aviso al acabar las transferencias, abrir al iniciar sesión y vivir solo en la barra de menús. |
| **Más Atajos** | Listar, descargar, crear enlaces y copiar entre nubes desde la app Atajos. |

### 🆕 Nuevo en el explorador

|  |  |
|---|---|
| **Columnas a tu gusto** | Ordena con un clic en la cabecera, en los dos sentidos; añade Tipo, Suma de comprobación o Estado, y agrupa por tipo o por fecha. |
| **Vista en columnas** | La tercera vista, como la del Finder, con ← y → entre columnas. |
| **Ir a la carpeta (⇧⌘G)** | Escribe una ruta, en esta cuenta o en otra («Dropbox:/Fotos»), o escribe sobre las migas con ⌘L. |
| **Recientes y favoritos** | Las veinte últimas carpetas, de cualquier cuenta; favoritos en el orden que quieras y a mano con ⌃1…⌃9. |
| **Inspector (⌘I)** | Tipo, tamaño, fechas, ruta, suma, copia local, versiones y enlaces de lo seleccionado, o el total de varios. |
| **Abrir con… y volver a subir** | Edita en cualquier app una copia vigilada; al guardar, sube los cambios por la cola verificada, y si la nube cambió mientras tanto conserva las dos versiones. |
| **Vista previa como Vista Rápida** | Pantalla completa, compartir, zoom y giro en imágenes, ⌘Y. |
| **Teclas del Finder** | ⌘D duplica, ⇧⌘N crea carpeta, ⌘E expulsa, y escribir un nombre lo selecciona. Barra lateral con teclado y VoiceOver. |

### 🆕 Nuevo en proveedores e integración

|  |  |
|---|---|
| **Nextcloud en el navegador** | Login Flow v2: inicias sesión en tu servidor, con dos pasos o SSO, y Nextcloud da a iCloudy una contraseña de aplicación propia. Las subidas grandes van por trozos (chunking v2) y se reanudan. |
| **WebDAV Digest y tokens** | Servidores que solo aceptan Digest, sin que la contraseña viaje, y tokens de acceso OAuth para ownCloud Infinite Scale y similares. |
| **SFTP que se reanuda** | Subidas y descargas que siguen desde el último byte confirmado, comprobando que el origen no ha cambiado. |
| **Enlaces `icloudy://`** | `icloudy://open?account=Trabajo&path=/Fotos`, `reveal`, `search?q=…`; «Copiar enlace de iCloudy» en cada elemento. Un enlace solo enseña: nunca borra, sube ni descarga. |
| **Línea de órdenes** | `icloudy ls`, `get`, `put`, `search`, `open`, `jobs run`, hablando con la app abierta. Va en `Contents/Helpers/icloudy`: `ln -s /Applications/iCloudy.app/Contents/Helpers/icloudy /usr/local/bin/icloudy` y después `icloudy pair`. El token no sale de `icloudy`: cada petición va firmada y vale una sola vez. Un trabajo guardado que envía a la papelera del destino lo que ya no está en el origen solo se lanza con `icloudy jobs run <nombre> --yes`. |
| **Más Atajos** | Subir a una ruta, crear carpetas, mover, enviar a la papelera (con confirmación), buscar devolviendo resultados, sincronizar un reflejo y enlaces con caducidad, con frases en castellano e inglés. |
| **Spotlight completo** | Opcional por cuenta: los nombres de todo el árbol, hasta un límite, además de lo abierto y los favoritos. |
| **AppleScript** | `list accounts`, `show "Dropbox:/Fotos"` y `search for "factura"`. |
| **Importar de rclone** | Los remotos WebDAV, SFTP, FTP, S3 y Azure de tu `rclone.conf` pasan a ser cuentas, con sus contraseñas (rclone solo las ofusca); los de Drive, OneDrive, Dropbox, Box y pCloud se conectan con el inicio de sesión de iCloudy, sin reutilizar los tokens de rclone. Revisas cada uno antes de guardar nada — [cómo](docs/IMPORTAR.md). |
| **Exportar e importar la configuración** | Cuentas, reflejos, trabajos, favoritos, búsquedas y ajustes en un archivo para otro Mac; las contraseñas, solo si lo pides, cifradas con scrypt y AES-256-GCM. Al importar no se pisa nada de lo que ya tienes — [cómo](docs/IMPORTAR.md). |

<br>

### 🆕 Lo último, aún sin publicar

|  |  |
|---|---|
| **Descargas HTTP que se reanudan** | Un corte a mitad de un archivo grande ya no lo empieza de cero en Drive, OneDrive, Dropbox, Box y WebDAV. |
| **Carpetas en paralelo** | Varios archivos de una misma carpeta viajan a la vez, y las partes de una subida a S3 también. |
| **Sincronización más viva y más barata** | Con Drive, OneDrive, Dropbox y Box, se pregunta al registro de cambios en vez de recorrer la carpeta entera cada cinco minutos. |
| **Comprimir y descomprimir** | Descarga una selección como un único ZIP, descomprime un ZIP al bajarlo o sube comprimido. |
| **Analizar espacio** | Qué ocupa cada carpeta de una nube, de mayor a menor, y cuáles son los archivos más grandes. |
| **Bloqueo con Touch ID** | Opcional, para la app y para las bóvedas con la contraseña guardada. |
| **Revisión de enlaces públicos** | Un aviso de los que caducan pronto y de los que siguen abiertos sin fecha ni contraseña. |
| **Permisos en SFTP** | Ver y cambiar los permisos de un archivo o de una carpeta entera. |

## 🚀 Instalación

> [!IMPORTANT]
> Todavía no hay binario publicado: la firma y notarización de Apple están en la hoja de ruta. De momento se compila
> desde el código. Necesitas macOS 14 o superior y Xcode con las herramientas de línea de comandos.

```bash
git clone https://github.com/ruvelro/iCloudy.git
cd iCloudy
bash scripts/make-signing-cert.sh   # una sola vez, si no tienes certificado de Apple (docs/OAUTH.md, «Firma local»)
bash scripts/build-app.sh
open dist/iCloudy.app
```

Para conectar cuentas de Google, Microsoft, Dropbox, Box o pCloud necesitas registrar tus propios identificadores OAuth —
el repositorio no incluye ninguno. Ten en cuenta que esos identificadores quedan dentro del `.app` que compilas, en
claro: es lo normal en un cliente de escritorio, porque la app tiene que presentarlos al proveedor, pero significa
que un paquete compilado no se comparte con nadie a quien no le darías también esas credenciales. La [guía de OAuth](docs/OAUTH.md) explica cómo, proveedor por proveedor.
**WebDAV, SFTP, FTP, S3, volúmenes, Mega, O2 y Telegram no necesitan registro**: funcionan nada más compilar. El bot de Telegram lo creas tú en BotFather, y su token es la credencial.

<br>

## 🔒 Privacidad y seguridad

- **Sin backend.** Tu Mac habla directamente con cada proveedor. No hay servidor de iCloudy por el que pasen tus
  archivos, tus nombres de archivo o tus credenciales.
- **Credenciales en el Llavero**, con `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`: no salen de este Mac, no entran
  en copias de iCloud y solo se leen con la sesión desbloqueada. La excepción es O2: su acceso se hace en las páginas
  del operador y las cookies de ese acceso viven en el contenedor de WebKit, como en un navegador. Ahí es donde se
  renueva la sesión sin preguntar nada, y desconectar la cuenta las borra.
- **OAuth con PKCE** y navegador externo. iCloudy nunca ve tu contraseña de Google, Microsoft, Dropbox ni Box. pCloud
  no devuelve el `state` de OAuth, así que la cuenta que conecta se te enseña para que la confirmes antes de guardarla.
- **SFTP sin confianza a ciegas.** La primera vez se muestra la huella `SHA256:` de la clave del servidor y no se
  envía nada secreto hasta que la aceptas; la clave queda en el Llavero y una distinta corta la conexión.
- **Borrar es reversible donde el proveedor lo permite.** Suprimir envía a la papelera del proveedor, y la pestaña
  **Papelera** deja restaurar lo enviado en Drive, Box, Dropbox, pCloud, Mega y Nextcloud; en OneDrive, lo enviado
  desde iCloudy en los últimos 30 días. O2 y los volúmenes usan su papelera pero no la listan. El borrado definitivo y
  «Vaciar papelera» existen, pero son acciones aparte, con su propia confirmación que dice que nadie podrá
  deshacerlo. FTP, SFTP y WebDAV sin Nextcloud no tienen papelera: ahí borrar es definitivo, y el diálogo de
  confirmación lo dice antes de hacerlo.
- **No se indexan contenidos.** Spotlight recibe el nombre y la ubicación de lo que abres y de tus favoritos, nunca
  lo que hay dentro de los archivos.
- **Sin telemetría.** Ninguna.
- **Bloqueo opcional con Touch ID o la contraseña del Mac.** Es un bloqueo de la interfaz, no un cifrado más: lo que
  hay en el disco y en el Llavero queda como estaba. Ver [SECURITY.md](SECURITY.md).

<br>

## 📍 Estado y hoja de ruta

**Ya funciona**

- [x] Trece proveedores, con las capacidades de cada uno declaradas y la interfaz adaptada
- [x] Subidas reanudables por bloques con verificación de integridad
- [x] Búsqueda global entre cuentas con filtros
- [x] Transferencia directa de nube a nube
- [x] Reflejos de carpeta local → nube con FSEvents
- [x] Vista previa Quick Look y exportación de documentos de Google
- [x] Modo sin conexión y caché de listados
- [x] Integración con Spotlight, Atajos (también desde Automator, con «Ejecutar atajo»), Servicios y Dock
- [x] Castellano e inglés
- [x] Papelera navegable con restaurar, borrado definitivo y vaciado, donde el proveedor lo permite
- [x] SFTP con SSH propio sobre CryptoKit, y FTPS explícito (`AUTH TLS`) — [cómo funciona](docs/FTP.md)
- [x] Compartir con personas, con permiso de ver o editar, y revocar accesos: Drive, OneDrive, Dropbox, Box y Nextcloud
- [x] Sincronización en ambos sentidos entre una carpeta del Mac y una de la nube, con línea base, conflictos que conservan las dos versiones y freno ante borrados masivos

- [x] pCloud y S3 con sus compatibles
- [x] Pestañas, doble panel, cola en paralelo con límite de ancho de banda, plan e informe de transferencias
- [x] Descargas verificadas, copias sin conexión, versiones, gestión de enlaces, comparador y buscador de duplicados
- [x] Bóvedas cifradas compatibles con Cryptomator, exclusiones en reflejos y diagnóstico exportable
- [x] Integración continua en GitHub Actions
- [x] Miniaturas, arrastrar al Finder, deshacer, renombrado en lote, búsquedas guardadas y búsqueda en todas las nubes
- [x] Claves SSH, versiones en pCloud y S3, papeleras de Nextcloud y OneDrive, credenciales temporales y perfiles en S3, subidas reanudables en Mega

**En camino**

- [ ] **Binario firmado y notarizado**: el empaquetado (`.zip`, `.dmg`, sumas SHA-256), la notarización, el aviso de versiones nuevas y el cask de Homebrew están listos y solo esperan un identificador de equipo de Apple — [distribución](docs/DISTRIBUCION.md). En el Mac App Store, no: [por qué](docs/DISTRIBUCION.md#mac-app-store-no)
- [ ] **Extensión del Finder (File Provider)**: el código está (`NSFileProviderReplicatedExtension` sobre los mismos proveedores, [File Provider](docs/FILEPROVIDER.md)) y se empaqueta al indicar un App Group, pero nunca se ha cargado en el Finder: hace falta un identificador de equipo de Apple que todavía no hay, así que está sin verificar
- [ ] **Mega**: probar el segundo factor y las cuentas anteriores a 2018 contra cuentas reales
- [ ] **pCloud, S3 y bóvedas**: probarlos contra cuentas reales y contra una bóveda creada por Cryptomator
- [ ] **Proton Drive**: necesita OpenPGP propio, y no se añadirá sin poder verificarlo contra cuentas reales
- [ ] **Más idiomas**

<br>

## 📚 Documentación

| | |
|---|---|
| [Detalles técnicos](docs/DETALLES.md) | La referencia larga: cada función, cada límite, cada decisión |
| [OAuth](docs/OAUTH.md) | Registrar los clientes de Google, Microsoft, Dropbox, Box y pCloud |
| [Distribución](docs/DISTRIBUCION.md) | Publicar una versión, firma y notarización, actualizaciones, Homebrew y el Mac App Store |
| [Pruebas reales](docs/PRUEBAS-REALES.md) | La batería contra cuentas de verdad: qué hace y cómo configurarla |
| [Mega](docs/MEGA.md) | El protocolo, la criptografía y por qué es experimental |
| [O2 Cloud](docs/O2.md) | Funambol OneMediaHub bajo la marca de O2 |
| [Telegram](docs/TELEGRAM.md) | Un canal privado como disco: el puente con teldrive y el proveedor nativo |
| [FTP](docs/FTP.md) | Qué hay, qué falta y lo que costaría añadirlo |
| [Vista previa](docs/PREVIEW.md) | Formatos, límites y consentimiento |
| [S3](docs/S3.md) | Puntos de acceso, firma, subidas multiparte y verificación |
| [Azure](docs/AZURE.md) | Shared Key y SAS, bloques reanudables, rangos y lo que falta |
| [pCloud](docs/PCLOUD.md) | API, regiones y registro del cliente |
| [Cifrado](docs/CIFRADO.md) | Bóvedas compatibles con Cryptomator: qué protege y qué no |
| [Diagnóstico](docs/DIAGNOSTICO.md) | Niveles, qué se oculta y qué se exporta |
| [Importar y exportar](docs/IMPORTAR.md) | Remotos de rclone y la configuración de iCloudy: qué se lleva y qué no |
| [Seguridad](SECURITY.md) | Qué criptografía es del sistema, cuál es propia y cómo avisar de un fallo |

<br>

## 🛠️ Desarrollo

```bash
swift test                       # todas las pruebas; HTTP simulado y servidores FTP y SSH locales
swift run iCloudyMain            # iterar sobre la interfaz
python3 scripts/mockups/generar.py  # rehacer las maquetas del README
swift scripts/render-mockups.swift  # y convertirlas en PNG
```

La estructura del código (módulos, `AppModel` y sus subsistemas, proveedores y capacidades, persistencia y concurrencia) se describe en [ARQUITECTURA.md](docs/ARQUITECTURA.md).

Sin dependencias externas: solo SwiftUI y las bibliotecas del sistema. Las pruebas cubren desde el flujo OAuth
completo con un navegador simulado por TCP hasta la criptografía de Mega contrastada con OpenSSL.

Las capturas de este README son **maquetas**, no capturas reales: viven en `scripts/mockups` y se renderizan a PNG
en un WKWebView, para que la documentación nunca enseñe cuentas ni archivos de nadie. Los iconos de archivo y de
nube que dibujan son los mismos trazos y los mismos colores que usa la app, así que no prometen nada que no haga.

<br>

## 📄 Licencia

**[GNU General Public License v3.0](LICENSE)** — Copyright © 2026 ruvelro.

Eres libre de usar, estudiar, modificar y redistribuir iCloudy. La condición es la de siempre en la GPL: si
distribuyes una versión modificada, tienes que publicar su código bajo esta misma licencia, para que quien la reciba
tenga la misma libertad que tú tienes ahora.

Se distribuye con la esperanza de que sea útil, pero **sin garantía de ningún tipo**.

<br>

<div align="center">
<sub>Hecho con SwiftUI para macOS · iCloudy no está afiliado a Google, Microsoft, Dropbox, Box, Mega, Telegram, O2 ni Apple</sub>
</div>
