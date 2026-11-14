--- Fixtures and stubs shared by the unit specs.
---
--- Only what several specs had each written for themselves, verbatim: a
--- scratch directory, the default `cfg`, argv lookups, and the fake
--- `vim.system` that dispatches on a probe container's entrypoint. Per-spec
--- data such as an `APP` table stays in the spec, where the values it
--- carries are the point of the test.
local H = {}

--- A fresh temporary directory. Callers delete it in `after_each`.
---@return string
function H.scratch()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, 'p')
  return dir
end

--- The config `config.load` returns for an absent `.rift.json`, with
--- `overrides` deep-merged over it.
---@param overrides table?
---@return table
function H.cfg(overrides)
  return vim.tbl_deep_extend(
    'force',
    { docker = { bin = 'docker', args = {} }, run = { extra_args = {} } },
    overrides or {}
  )
end

--- Index of the first occurrence of `flag` in `argv`, or nil.
---@param argv string[]
---@param flag string
---@return integer?
function H.index_of(argv, flag)
  for i, a in ipairs(argv) do
    if a == flag then
      return i
    end
  end
  return nil
end

--- The `--entrypoint` value of a `docker run` argv.
---@param argv string[]
---@return string
function H.entrypoint(argv)
  return argv[H.index_of(argv, '--entrypoint') + 1]
end

--- The root a server config's `root_dir` gives a buffer named `name`, or nil
--- when it declines, as Neovim's enable callback would see it. An answer
--- may come later than the call, so it waits a moment for one. The buffer
--- is scratch and wiped again; `setup`, when given, runs on it first.
---@param conf table a `vim.lsp.config()` table
---@param name string
---@param setup fun(buf: integer)?
---@return string?
function H.root_for(conf, name, setup)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, name)
  if setup then
    setup(buf)
  end
  local root
  local ok, err = pcall(conf.root_dir, buf, function(dir)
    root = dir
  end)
  if ok then
    vim.wait(50, function()
      return root ~= nil
    end, 5)
  end
  vim.api.nvim_buf_delete(buf, { force = true })
  if not ok then
    error(err, 0)
  end
  return root
end

--- Fake `vim.system`, dispatching on the container entrypoint.
---
--- `results` is a list of `{ entrypoint = "python3", code = 0, stdout = ... }`
--- consulted in order; the first whose entrypoint matches wins. `arg`, when
--- given, must also be one of the argv's elements, for two probes of the
--- same entrypoint (`rustc -vV`, `rustc --print sysroot`). An argv nothing
--- matches exits 127, as docker does for a missing entrypoint.
---@param results table[]
---@return table calls every `{ argv, opts }` passed to `vim.system`, in order
---@return function restore
function H.stub_system(results)
  local original = vim.system
  local calls = {}

  vim.system = function(argv, opts)
    calls[#calls + 1] = { argv = argv, opts = opts }
    for _, r in ipairs(results) do
      if r.entrypoint == H.entrypoint(argv) and (r.arg == nil or vim.tbl_contains(argv, r.arg)) then
        return {
          wait = function()
            return { code = r.code or 0, stdout = r.stdout or '', stderr = r.stderr or '' }
          end,
        }
      end
    end
    return {
      wait = function()
        return { code = 127, stdout = '', stderr = 'docker: executable file not found in $PATH' }
      end,
    }
  end

  return calls, function()
    vim.system = original
  end
end

return H
