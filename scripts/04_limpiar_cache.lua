-- =====================================================================
--  Sistema de Gestión de Reservas para Coworking
--  04 - Limpieza de la caché (mantenimiento)
--
--  Borra las claves que coinciden con un patrón usando SCAN (no bloquea
--  Redis como KEYS). Por defecto solo la caché: no toca sesiones, tokens
--  revocados ni métricas.
--
--  Uso:
--    redis-cli --eval scripts/04_limpiar_cache.lua
--    redis-cli --eval scripts/04_limpiar_cache.lua , "coworking:cache:disponibilidad:*"
--
--  Devuelve la cantidad de claves eliminadas.
-- =====================================================================

local patron = ARGV[1] or 'coworking:cache:*'

-- Protección: solo se permiten patrones dentro del prefijo de la caché.
if string.sub(patron, 1, 16) ~= 'coworking:cache:' then
  return redis.error_reply('Solo se permiten patrones que empiecen con coworking:cache:')
end

local cursor = '0'
local eliminadas = 0
repeat
  local resultado = redis.call('SCAN', cursor, 'MATCH', patron, 'COUNT', 500)
  cursor = resultado[1]
  local claves = resultado[2]
  if #claves > 0 then
    eliminadas = eliminadas + redis.call('DEL', unpack(claves))
  end
until cursor == '0'

return eliminadas
