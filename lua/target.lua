-- Host/Target abstraction layer.
-- Currently implements "local" host; structured so future remote Rex hosts
-- (via rex.server(label)) can plug in without changing state-machine or DAG logic.

local M = {}

function M.resolve(host_label)
  local label = host_label or "local"
  if label == "local" or label == "" then
    return {
      kind = "local",
      label = "local",
      exec = function(argv, opts)
        return rex.exec(argv, opts)
      end,
      rex_api = rex,
    }
  end
  local srv = rex.server(label)
  return {
    kind = "remote",
    label = label,
    exec = function(_argv, _opts)
      -- Rex 1.0.1 does not expose rex.exec.session yet.
      return nil, "remote exec is not supported on rex 1.0.1 for host: " .. label
    end,
    rex_api = srv,
  }
end

return M
