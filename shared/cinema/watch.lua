local mp = require('mp')
local pos, length, playing = 0, 0, false
local function report(eof)
    if not playing then return end
    pos = math.floor(mp.get_property_number('time-pos',pos))
    length = math.floor(mp.get_property_number('duration',length))
    io.stdout:write(string.format("OLD_PROGRESS %d %d %d\n",pos,length,eof and 1 or 0))
    io.stdout:flush()
end
mp.register_event('file-loaded', function() playing=true; report(false) end)
mp.add_periodic_timer(3, function() report(false) end)
mp.register_event('end-file', function(e) report(e.reason == 'eof'); playing=false end)
