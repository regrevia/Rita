# Agent Office

Settings → Built-in Plugins → Agent Office toggles the sidebar strip. Each agent has one icon. A dot marks activity. Click to jump to a session, or drag the icon into a group to [choose the next speaker](AGENT_HANDOFF.md). Click the building to see concurrent sessions. Hover for a session title or scroll horizontally when the strip is full.

Click the member avatars at the top right of a group chat to see the current room. The expanded activity panel uses the same scene. With Reduce Motion enabled, use the member list for status.

Desktop activity comes from Rita's live streams and relays. The interval applies to a local SQLite snapshot of other Rita runs, including CLI pipelines. It defaults to 5 seconds and supports 1, 2, 5, 10, 30 or 60 seconds. Changing the interval refreshes immediately. Hiding the strip cancels the timer. External activity includes the latest 100 running rows started within 24 hours. An interrupted process that never recorded completion can remain visible during that window. Independent vendor terminals are outside this scope.

Only the open popover loads WebKit. It receives ephemeral identifiers, display names, engine types, animation states and jump availability. Session titles stay in SwiftUI. No external server, vendor logs, prompts or credentials are needed.

## Renderer sources

The bundled Office directory adapts [whatsmyagentdoing at c974ac0](https://github.com/Charonyuu/whatsmyagentdoing/tree/c974ac0167f1539ba8caa81c54c220f78eeea6dd) under MIT. The project license is in LICENSE.txt. The native strip and bridge are Rita code.

- office.js uses the upstream public script without logo preloading.
- office3d.js exposes Office3D on window and resolves Kenney GLB paths through models.js. The latter maps each original asset path to its base64 GLB data URL. Both are loaded only on demand. WebGL failure falls back to 2D.
- THREE.txt and MESH.txt cover Three.js and meshoptimizer. Kenney's CC0 notices are included alongside them.
