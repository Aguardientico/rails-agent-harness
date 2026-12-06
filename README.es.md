# rails_agent_harness

Instala instrucciones, las skills `rails-review` y `rails-verify` y verificaciones
para agentes que trabajan en Rails. El único verificador es `bin/agent-check`.

```sh
bundle add rails_agent_harness --group development
bin/rails g agent_harness:install
bin/agent-check verify-install
bin/agent-check
```

| Cliente | Nivel instalado |
|---|---|
| Claude Code | Instrucciones y skills. Guardia antes de editar, control de publicación en `Bash`, lint posterior y `Stop` bloqueante |
| Codex CLI | AGENTS.md y skills. `PreToolUse` lee parches `apply_patch` (incluidos movimientos) y controla la publicación en `Bash`. Lint posterior y `Stop` bloqueante |
| Copilot VS Code (harness Copilot), CLI y coding agent de GitHub | Instrucciones y skills nativas. `preToolUse` para archivos y para publicar con `bash` o `powershell`, `postToolUse` y `agentStop` con respuestas JSON propias |
| Cursor Agent | AGENTS.md y skills. `preToolUse` para archivos y para publicar con `Shell`, lint diagnóstico tras editar y comprobación con un mensaje de continuación en `stop` |
| Gemini CLI | GEMINI.md y skills. `BeforeTool` para archivos y para publicar con `run_shell_command`, `AfterTool` y `AfterAgent` con rechazo y avisos al agente |
| Cline y Roo Code | Reglas y skills. Sin adaptadores de hooks instalados |
| Amp y Windsurf / Devin Local actual | AGENTS.md y skills compartidas. Sin adaptadores de hooks instalados |
| Junie CLI / IDE | Skills en `.junie` y guías en AGENTS.md (actualiza `.junie/AGENTS.md` solo si existe). Sin adaptador de hooks |
| JetBrains AI Assistant | Reglas; seleccionar Always en el IDE y comprobar que se adjuntan |
| Aider | `aider --config .aider.agent-harness.yml`: carga AGENTS.md y ejecuta bin/agent-check como auto-test después de editar |

Revisa y confía en el proyecto, y aprueba los hooks en cada cliente cuando lo
requiera. Codex exige confianza en sus hooks por separado; el generador no los
aprueba. Copilot también importa configuraciones de Claude; los comandos generados de
Claude solo se ejecutan cuando existe CLAUDE_PROJECT_DIR. En VS Code selecciona el harness Copilot: no se instala el formato del
antiguo agente Local. Inicia los clientes en la raíz de la aplicación Rails.
Si ya existe `CLAUDE.md`, añade allí la importación de `AGENTS.md`.

El coding agent requiere Ruby, bundle (incluida esta gema de desarrollo), linters
y base de pruebas preparados en su entorno; configura los
[setup steps oficiales](https://docs.github.com/en/copilot/how-tos/copilot-coding-agent/customizing-the-development-environment-for-copilot-coding-agent).
Las sesiones remotas necesitan los archivos de proyecto y dependencias allí.

Las garantías son distintas: los hooks previos cubren herramientas de archivos
reconocidas, no escrituras por shell, cualquier MCP ni todas las rutas del editor.
Cursor solo muestra el lint posterior como diagnóstico; su hook stop devuelve los
fallos al agente. Sus versiones antiguas sin preToolUse solo detectan después.
Las comprobaciones de migraciones son heurísticas y no demuestran que se usó el
generador. Los hooks permiten terminar tras un reintento para evitar bucles;
`bin/agent-check` en CI sigue siendo la barrera final.

Cada skill tiene una plantilla de `SKILL.md` compartida por los clientes. El
manifiesto de clientes se mantiene aparte.
El instalador conserva instrucciones propias y mezcla hooks sin eliminar los
existentes. `--skip-client-hooks` omite los hooks nuevos; `--skip-claude-hooks`
omite los de Claude; `--skip-skills` omite todas las skills. `--force-client-files` reemplaza skills y la configuración generada de Aider sin
restablecer config/agent_harness.yml. `--force` también restablece ese archivo.

El instalador verifica sus archivos al terminar. `bin/agent-check verify-install`
comprueba skills y bloques administrados con SHA-256, y la presencia de comandos
de hooks. Permite cambiar ajustes del cliente, configuración del verificador y
texto propio fuera de los bloques, sin copiar configuraciones existentes. Una skill editada se conserva y la instalación falla
hasta reconciliarla. JSON inválido o con comentarios se conserva y se informa
como error. La verificación no demuestra que un cliente haya aprobado/cargado sus
hooks. No se instala un servidor MCP: ofrecer una herramienta no obliga a usarla.

## Verificación de extremo a extremo

1. Usa la skill `rails-verify`. Ejecuta `bin/agent-check review-context` para
   leer `REVIEW.md` desde la rama base, identificar cambios en los archivos que
   definen las reglas y responder con evidencia a la lista de comprobación del diff.
2. Consulta `config/agent_harness_features.yml`, el mapa de flujos de usuario.
   Si falta un flujo, `bin/rails g agent_harness:flow checkout --as customer --goal "Paga y ve el recibo"`
   añade la entrada y una prueba de sistema que falla hasta que la completes.
   Vaciarla, saltarla o dejarla fuera con un filtro no la hace pasar: `flows`
   ejecuta cada archivo de prueba por separado y exige que al menos un ejemplo
   se haya ejecutado (falla sin ejemplos, con todos en `skip` o `pending`, o si
   la salida no trae el resumen de RSpec o Minitest).
   Las apps nuevas de Rails 8.1 (desde 8.1.2) ya no traen `test/application_system_test_case.rb`:
   en una app con Minitest el generador lo crea con `driven_by :rack_test` si
   falta (si existe, no lo toca). Las pruebas de sistema necesitan la gema `capybara`.
   Asocia al flujo sus rutas de código y archivos de prueba. Prueba lo que ve el
   usuario y añade pruebas de propiedades o diferenciales cuando corresponda.
3. Ejecuta `bin/agent-check verify`. Incluye la comprobación de arranque (`boot`)
   y las pruebas de los flujos afectados (`flows`). Guarda los resultados y una
   huella del cambio en `tmp/agent_harness/verification.json`. Verifica en una
   rama creada desde la base: la evidencia registrada en la propia rama base, o
   sin encontrarla, no compara nada y el control de publicación la rechaza.
   «Sin encontrarla» significa que git respondió que no existen `<base>` ni
   `origin/<base>`, o que no comparten historia con `HEAD`; el aviso dice cuál.
   Si git falla por otro motivo (una referencia a un objeto que falta, un
   repositorio dañado, git ausente o interrumpido), es un error que detiene
   `agent-check`, `verify`, `stamp`, `review-context` y el control; nunca se
   interpreta como una rama que falta. Si cambias archivos
   después, vuelve a verificar antes de crear el commit. `bin/agent-check stamp`
   genera una línea opcional `Verified-by` para el mensaje del commit.
4. Los hooks de la tabla controlan `git push` y `gh pr create` (o `gh pr new`),
   también dentro de una sustitución de comandos o del script que recibe
   `sh -c`, `bash -c` o `eval`. Requieren un
   árbol de trabajo limpio y evidencia vigente de una verificación satisfactoria.
   Solo ven la línea del comando de shell y el checkout actual, no la rama o el
   remoto que nombra el push; haz el commit antes del push, en otro comando.
   No detienen a quien publica por otra vía (una herramienta MCP, la interfaz
   web, un script, un heredoc o un alias de shell). La evidencia es un archivo
   local sin firma: el control protege frente a agentes que cooperan y no es
   una barrera de seguridad.
   Si el control no puede inspeccionar una publicación (configuración rota, `git` que
   falla, evidencia ilegible o entrada del hook que no puede leer), la deniega e
   indica el motivo; nunca la deja pasar. Los hooks tienen su propio plazo, porque
   lo que hace cada cliente cuando un hook agota su tiempo depende del cliente (la
   mayoría deja pasar la herramienta): cada hook responde antes del tiempo límite
   de su cliente, que lee de la configuración del cliente en la app (o usa el del
   instalador si no lo encuentra), con un margen del 20 %, entre 2 y 15 segundos (la
   mitad del tiempo límite si este es menor de 4 segundos), contado desde que
   arranca el proceso. Al vencer el plazo detiene los
   subprocesos que inició y responde él mismo: los controles previos deniegan la
   herramienta y los hooks posteriores y de `stop` informan de que no se comprobó
   nada. Un hook que no llega a arrancar (sin Ruby, bundle roto) sigue la política
   del cliente: Cursor bloquea la herramienta porque el instalador pone
   `failClosed: true` en sus dos hooks `preToolUse` (`verify-install` avisa si se
   quita, y reinstalar lo añade a los hooks antiguos conservando tus tiempos);
   Copilot la deniega si un hook previo termina con error; otros clientes pueden
   dejarla pasar. `guards.pull_request.enabled: false` desactiva el control.
   CI sigue siendo la barrera para fusionar. Los hooks de Cursor siguen la
   referencia de hooks a la que redirige su URL de documentación (leída el
   2026-12-06) y la suite ejecuta los comandos instalados de Cursor contra las
   reglas de esa referencia para cada fallo (entrada inválida, configuración
   rota, git roto, bloqueo, caída, hook que no arranca); no se han ejecutado
   dentro de la aplicación Cursor.

Tras tres rondas fallidas, detente y pide ayuda a una persona. Informa de los
comandos, sus resultados, los flujos probados y lo que quedó por verificar.
Corrige la causa de las pruebas intermitentes o retíralas y explica el motivo
en el commit. `test_hygiene` detecta patrones de `sleep` y reintentos añadidos a
pruebas, así como las gemas de reintento en `Gemfile`, y las pruebas que un
cambio deja sin ejecutar: `skip` y `pending` (llamadas o metadatos), `xit`,
`xdescribe` y las demás formas con `x`, un ejemplo sin cuerpo y el foco (`fit`,
`fdescribe`, `focus: true`, `:focus`, minitest-focus), que impide que se ejecute
el resto de la suite. Evita modificar reglas,
aserciones, configuración, hooks o CI para que pase el cambio. Si se detecta el
mismo tipo de fallo dos veces, propón una regla breve y fechada en `REVIEW.md`.
Revisa la lista cada trimestre o cuando supere unas 20 reglas. Retira las que
lleven seis meses sin detectar un problema o que ya aplique un verificador.

`brakeman` (si está activado y Brakeman está instalado; si no, se informa como
omitido con el motivo) se ejecuta cuando
cambia (o se borra) algo en `app/`, `config/` o `lib/`, el `Gemfile`, `Gemfile.lock`
o `.ruby-version`, y falla con cualquier aviso de Brakeman, sea cual sea su
confianza, y con cualquier error de escaneo. Brakeman también evalúa la versión de
Ruby que declara la app, así que un Ruby vulnerable o sin soporte hace fallar la
comprobación hasta actualizarlo (usa 3.3.14, 3.4.13, 4.0.10 o posteriores). Los
avisos aceptados por una persona van en `config/brakeman.ignore`, que
`review-context` señala como archivo protegido. Una clave desconocida en
`config/agent_harness.yml` o un `Gemfile.lock` ilegible son errores, no avisos.
Un hook que no puede hacer su trabajo nunca termina con éxito. En Claude Code,
`pre-tool-use` y `pre-shell` bloquean la llamada con código 2 y el motivo (entrada
ilegible, configuración rota, `git` que falla), y `post-tool-use` y `stop` terminan
con código 1. En Codex, Copilot, Cursor y Gemini, la guardia previa a editar y el
control de publicación deniegan la llamada en el protocolo del cliente. CI ejecuta
Rails 8.1 y Rails `main` como trabajos obligatorios; ninguno tiene permitido fallar.

Consulta la [guía de verificación](docs/verification.md).

La suite prueba contratos de entrada/salida documentados y la instalación desde
la gema empaquetada. Esa prueba de humo también ejecuta la verificación y las
pruebas de flujo generadas con Minitest y con RSpec en una app nueva de Rails 8.1. Cada
verificación de un cambio de flujo debe ejecutar allí RuboCop, Brakeman, tests, boot y flows
(ninguno omitido) con el código de salida esperado, informar de cuántos ejemplos se
ejecutaron y hacer fallar `flows` cuando la prueba del flujo se queda sin ejemplos. No se afirma una certificación con sesiones autenticadas de
todos los clientes. Consulta [fuentes oficiales y límites](docs/agent-clients.md),
el [README en inglés](README.md) y su configuración detallada.
