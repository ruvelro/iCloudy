# Vista previa

Este documento empezó siendo el plan de la vista previa y hoy describe lo que hay. Lo que sigue etiquetado como
«primera versión» o «segunda fase» es el histórico de cómo se hizo, no trabajo pendiente: todo lo que se nombra
aquí está implementado.

Además de PDF, imágenes y texto, se previsualizan Google Docs, Sheets, Slides y Drawings exportados a un PDF temporal mediante `files.export` (sin confirmación de tamaño porque Google limita la exportación a 10 MB), audio y vídeo reproducidos con AVKit (por partes mientras llegan donde el proveedor lo permite, descargados completos en los demás; ver «Audio y vídeo por partes»), y documentos de Office e iWork mediante Quick Look tras comprobar su cabecera (contenedor ZIP para los formatos modernos, OLE para los antiguos, `{\rtf` para RTF). Los formatos de audio y vídeo dependen de los codecs de macOS; un archivo no reproducible se rechaza antes de abrir el reproductor.

## Primera versión

Objetivo: consultar un archivo sin elegir dónde guardarlo y sin dejar una copia permanente administrada por iCloudy. No significa cero descarga: para Quick Look necesitamos una copia local temporal.

## Comportamiento

- Un archivo seleccionado + barra espaciadora, o menú contextual «Vista previa». Escape cierra. El doble clic mantiene su comportamiento actual.
- PDF, imágenes habituales (JPEG, PNG, HEIC) y texto plano/código en modo de lectura. No ejecutar HTML, scripts, aplicaciones ni macros. Carpetas, archivos comprimidos y formatos no admitidos muestran información y la opción de descargar.
- PDF e imágenes mediante Quick Look en una ventana de iCloudy; texto/código en un visor nativo de texto plano sin ejecución ni enlaces automáticos. Sin edición ni subida automática. Botón «Guardar copia…» para conservarlo expresamente, sin sobrescribir archivos existentes.
- Los textos grandes muestran únicamente el primer MB para mantener el visor ligero. «Guardar copia…» conserva el contenido completo descargado.
- Google Docs/Sheets/Slides: «Abrir en navegador» y exportación explícita siguen ahí, y desde la segunda fase se exportan además a un PDF temporal, respetando los límites de Google.
- Audio, vídeo y documentos de Office llegaron en la segunda fase, ya hecha, tras validar formatos, codecs y tamaño. Quick Look trabaja con un archivo local; el audio y el vídeo, además, se reproducen por partes donde el proveedor lo permite (sección siguiente).

## Audio y vídeo por partes

En Google Drive, OneDrive, Dropbox, Box, S3, Azure, WebDAV, pCloud y SFTP (la capacidad `streamsMedia` de cada
proveedor), un archivo de audio o vídeo cuyo tamaño se conoce no se descarga antes de reproducirlo:

- El reproductor recibe un `AVURLAsset` con un esquema propio (`icloudy-stream:`). `MediaStream`
  (`Preview/MediaStream.swift`), su `AVAssetResourceLoaderDelegate`, responde a la pregunta de contenido con el tipo
  (el UTType de la extensión), la longitud y que admite rangos, y a cada petición de datos con los bytes que pide,
  leídos con `CloudAPI.read(file:range:)`: una petición `Range` en los proveedores HTTP (Azure firma `x-ms-range`) y
  una lectura en su desplazamiento en SFTP, que espera detrás de una transferencia en curso porque la sesión tiene un
  solo canal.
- Las lecturas van por bloques de 1 MiB en `StreamCache`, que guarda los 24 más recientes en memoria y lee por
  adelantado los dos siguientes al que se pide. Nada se escribe en disco, así que no hay temporal que limpiar ni
  espacio libre que comprobar.
- Cuando el reproductor abandona una petición (un salto a otro punto) se cancela la lectura que esperaba, si nadie
  más la espera; al cerrar la vista previa, o al cambiar de archivo, se cancelan todas.
- El consentimiento no cambia: por encima del límite o con tamaño desconocido se pregunta igual, con un texto que
  dice que se reproducirá por partes, porque verlo entero mueve tantos bytes como descargarlo. Sin tamaño no hay
  streaming (el reproductor necesita la longitud) y se descarga como antes.
- Si el reproductor no acepta el archivo así, la misma vista previa lo descarga completo y lo vuelve a intentar con
  la copia temporal. Una copia sin conexión, cuando existe, se usa siempre en lugar de la red.
- Sin copia local no hay «Guardar copia…», compartir ni «Abrir con» en la barra; en su lugar, «Descargar…» encola una
  descarga normal, verificada. Lo reproducido no pasa por la verificación de suma, que necesita el archivo entero.

## Descarga, tamaño y limpieza

1. Descargar únicamente al solicitar la vista previa; nunca al seleccionar una fila o listar una carpeta.
2. Mostrar tamaño, progreso y Cancelar. Pedir confirmación por encima de 100 MB o si el tamaño es desconocido. El límite autorizado es 100 MB para tamaños desconocidos/pequeños y el tamaño anunciado para archivos mayores confirmados. Cancelar si el servidor anuncia o envía más bytes. Reservar margen de 20 MB al comprobar el espacio libre; macOS puede necesitar espacio adicional para generar la representación.
3. Guardar en una carpeta temporal privada de iCloudy, una por vista previa y nombrada con un identificador aleatorio, con nombres locales seguros. No usar Descargas ni añadir contenido a favoritos/caché offline.
4. Reutilizar la copia solo mientras la vista previa esté abierta. Al cambiar de archivo, cerrar el visor o desconectar la cuenta, cancelar las descargas pendientes y eliminar sus temporales después de que el visor deje de usarlos.
5. Limpiar también al salir y al siguiente arranque para recuperar residuos tras un cierre inesperado. No borrar carpetas ajenas ni archivos guardados expresamente.
6. Si no hay conexión, permisos o soporte de formato, mostrar un mensaje claro y conservar la navegación. No descargar ni abrir en otra aplicación automáticamente como alternativa.

La limpieza cubre los temporales creados por iCloudy; no es una garantía de borrado seguro ni de ausencia de cachés internas de Quick Look/macOS.

## Verificación

- Vista previa desde lista y cuadrícula; teclado y menú contextual.
- Ambos proveedores; mismo nombre en dos cuentas sin mezcla de contenidos.
- Archivos vacíos, grandes, tamaño desconocido, nombre malicioso y formato no soportado.
- Cambiar rápidamente de selección, cerrar durante la descarga y desconectar la cuenta.
- Fallo de red, falta de espacio y recuperación tras cierre inesperado.
- «Guardar copia» conserva únicamente el destino elegido y no cambia el archivo remoto.

La suite automatizada cubre selección de formatos, consentimiento por tamaño, límites de bytes, disco insuficiente, texto vacío y truncado, contenido inválido, cambio de cuenta, cancelación, fallo de red, copia sin sobrescritura y limpieza de temporales tras cierre/arranque. La inspección del visor nativo requiere ejecutar la app en macOS; las pruebas locales no autorizan operaciones sobre cuentas reales.

Verificación manual en macOS: Espacio en lista y cuadrícula, Escape/Espacio para cerrar, texto de demo, menú contextual y rechazo de binarios no compatibles; PDF real de Google Drive renderizado en Quick Look. Se corrigió un doble cierre del visor nativo detectado en esta prueba. Cierre posterior verificado sin terminar la app y sin archivos restantes en su carpeta de temporales. OneDrive no se ha validado con una cuenta real: sigue pendiente su configuración OAuth.

Referencias: [QLPreviewPanel](https://developer.apple.com/documentation/quicklookui/qlpreviewpanel), [URL local requerida](https://developer.apple.com/documentation/quicklookui/qlpreviewitem/previewitemurl).
