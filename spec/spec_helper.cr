require "spec"
require "../src/cordon"

private def set_env(key : String, value : String?) : Nil
  if value
    ENV[key] = value
  else
    ENV.delete(key)
  end
end

# Sets *vars* (nil deletes) for the duration of the block, then restores them.
def with_env(vars, &)
  saved = vars.keys.to_h { |key| {key, ENV[key]?} }
  begin
    vars.each { |key, value| set_env(key, value) }
    yield
  ensure
    saved.each { |key, value| set_env(key, value) }
  end
end

# Returns a command that runs for a minute inside the sandbox under
# Preset::System alone. It needs no network, which rules out ping.exe: MXC
# denies loopback too. It needs no console, which rules out timeout.exe.
def sandboxed_wait_command : Array(String)
  {% if flag?(:win32) %}
    ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", "Start-Sleep 60"]
  {% else %}
    ["sleep", "60"]
  {% end %}
end
