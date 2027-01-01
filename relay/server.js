import { createServer } from 'node:http'
import { WebSocketServer, WebSocket } from 'ws'

// A room holds two live sockets only. Pairing secrets never leave the devices.
const rooms = new Map()
const server = createServer((req, res) => {
  res.writeHead(req.url === '/health' ? 200 : 404).end()
})
const sockets = new WebSocketServer({ server, path: '/link', maxPayload: 524288, perMessageDeflate: false })
sockets.on('connection', (socket, request) => {
  const room = request.headers['x-rita-room']
  const role = request.headers['x-rita-side']
  if (!/^[0-9a-f]{64}$/.test(room) || !['mac','phone'].includes(role) || sockets.clients.size > 512) return socket.close(1008)
  const pair = rooms.get(room) ?? {}
  if (pair[role]) return socket.close(1008)
  rooms.set(room, pair)
  pair[role] = socket
  const peer = () => pair[role === 'mac' ? 'phone' : 'mac']
  socket.on('error', () => socket.terminate())
  socket.on('close', () => {
    delete pair[role]
    if (!peer()) rooms.delete(room)
    else peer().send('offline')
  })
  socket.on('pong', () => { socket.alive = true })
  let window = Date.now(), bytes = 0, frames = 0
  socket.on('message', (data, binary) => {
    if (Date.now() - window >= 10000) { window = Date.now(); bytes = frames = 0 }
    bytes += data.length
    if (!binary || ++frames > 100 || bytes > 8 * 1024 * 1024) return socket.close(1008)
    const other = peer()
    if (other?.readyState === WebSocket.OPEN) {
      if (other.bufferedAmount > 1048576) return other.terminate()
      other.send(data)
    }
  })
  if (peer()?.readyState === WebSocket.OPEN) pair.mac.send('ready')
})
setInterval(() => {
  for (const socket of sockets.clients) {
    if (socket.alive === false) socket.terminate()
    else if (socket.readyState === WebSocket.OPEN) { socket.alive = false; socket.ping() }
  }
}, 25000)
server.listen(18749, '127.0.0.1')
