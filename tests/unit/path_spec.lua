local path = require('rift.path')

local function bind(source, destination)
  return { type = 'bind', source = source, destination = destination, rw = true }
end

local MOUNTS = {
  bind('/Users/me/proj', '/app'),
  bind('/Users/me/proj/node_modules', '/app/node_modules'),
  {
    type = 'volume',
    name = 'pgdata',
    source = '/var/lib/docker/volumes/pgdata/_data',
    destination = '/var/lib/postgresql',
  },
}

describe('rift.path', function()
  local map

  before_each(function()
    map = path.new(MOUNTS)
  end)

  describe('to_container()', function()
    it('maps a file under the project mount', function()
      assert.equals('/app/src/a.py', map:to_container('/Users/me/proj/src/a.py'))
    end)

    it('maps the mount root itself', function()
      assert.equals('/app', map:to_container('/Users/me/proj'))
    end)

    it('prefers the longest matching prefix', function()
      assert.equals(
        '/app/node_modules/x/index.js',
        map:to_container('/Users/me/proj/node_modules/x/index.js')
      )
    end)

    it('returns nil when unmapped', function()
      assert.is_nil(map:to_container('/Users/me/other/a.py'))
    end)

    it('does not match across a component boundary', function()
      assert.is_nil(map:to_container('/Users/me/proj2/a.py'))
    end)

    it('strips trailing slashes', function()
      assert.equals('/app/src', map:to_container('/Users/me/proj/src/'))
      assert.equals('/app', map:to_container('/Users/me/proj/'))
    end)

    it('normalises the input', function()
      assert.equals('/app/src/a.py', map:to_container('/Users/me/proj/src/./sub/../a.py'))
    end)
  end)

  describe('to_host()', function()
    it('maps a file under the project mount', function()
      assert.equals('/Users/me/proj/src/a.py', map:to_host('/app/src/a.py'))
    end)

    it('maps the mount root itself', function()
      assert.equals('/Users/me/proj', map:to_host('/app'))
    end)

    it('prefers the longest matching prefix', function()
      assert.equals(
        '/Users/me/proj/node_modules/x/index.js',
        map:to_host('/app/node_modules/x/index.js')
      )
    end)

    it('returns nil when unmapped', function()
      assert.is_nil(map:to_host('/usr/local/lib/python3.11/site-packages/requests/api.py'))
    end)

    it('does not match across a component boundary', function()
      assert.is_nil(map:to_host('/app2/x'))
    end)

    it('strips trailing slashes', function()
      assert.equals('/Users/me/proj/src', map:to_host('/app/src/'))
    end)

    it('ignores volumes', function()
      assert.is_nil(map:to_host('/var/lib/postgresql/data'))
      assert.is_nil(map:to_container('/var/lib/docker/volumes/pgdata/_data'))
    end)
  end)

  describe('round trip', function()
    it('is stable for nested mounts', function()
      for _, host in ipairs({
        '/Users/me/proj/src/a.py',
        '/Users/me/proj/node_modules/x/index.js',
        '/Users/me/proj',
      }) do
        assert.equals(host, map:to_host(map:to_container(host)))
      end
      for _, container in ipairs({ '/app/src/a.py', '/app/node_modules/x/index.js', '/app' }) do
        assert.equals(container, map:to_container(map:to_host(container)))
      end
    end)
  end)

  describe('in_mount()', function()
    it('returns the matching entry for either side', function()
      local m = map:in_mount('/Users/me/proj/src/a.py', 'host')
      assert.equals('/Users/me/proj', m.source)
      assert.equals('/app', m.destination)

      m = map:in_mount('/app/node_modules/x', 'container')
      assert.equals('/Users/me/proj/node_modules', m.source)
    end)

    it('returns nil when unmapped', function()
      assert.is_nil(map:in_mount('/nope', 'host'))
      assert.is_nil(map:in_mount('/nope', 'container'))
    end)

    it('rejects an unknown side', function()
      assert.has_error(function()
        map:in_mount('/app', 'sideways')
      end)
    end)
  end)

  describe('new()', function()
    it('handles a mount whose source is a parent of the project root', function()
      local mono = path.new({ bind('/Users/me/mono', '/work') })
      assert.equals('/work/proj/src/a.py', mono:to_container('/Users/me/mono/proj/src/a.py'))
      assert.equals('/Users/me/mono/proj/src/a.py', mono:to_host('/work/proj/src/a.py'))
    end)

    it('normalises mount entries with trailing slashes', function()
      local m = path.new({ bind('/Users/me/proj/', '/app/') })
      assert.equals('/app/a.py', m:to_container('/Users/me/proj/a.py'))
      assert.equals('/Users/me/proj/a.py', m:to_host('/app/a.py'))
    end)

    it('handles a root-level container destination', function()
      local m = path.new({ bind('/Users/me/proj', '/') })
      assert.equals('/src/a.py', m:to_container('/Users/me/proj/src/a.py'))
      assert.equals('/', m:to_container('/Users/me/proj'))
      assert.equals('/Users/me/proj/src/a.py', m:to_host('/src/a.py'))
      assert.equals('/Users/me/proj', m:to_host('/'))
    end)

    it('accepts nil and empty mount tables', function()
      assert.is_nil(path.new(nil):to_host('/app'))
      assert.is_nil(path.new({}):to_container('/Users/me/proj'))
    end)

    it('skips entries missing a source or destination', function()
      local m = path.new({ { type = 'bind', destination = '/app' } })
      assert.is_nil(m:to_host('/app/a.py'))
    end)

    it('is immutable: mounts() returns a copy', function()
      local mounts = map:mounts()
      mounts[1].source = '/hacked'
      assert.equals('/app/a.py', map:to_container('/Users/me/proj/a.py'))
    end)
  end)
end)

describe('rift.path alias mounts', function()
  local ROOT = '/Users/me/proj'
  local map = path.new({
    { type = 'alias', destination = ROOT .. '/node_modules', alias = '/src/node_modules' },
    { type = 'bind', source = '/cache/bin', destination = '/opt/rift' },
  })

  it('rebases a path under an alias onto where the app has it', function()
    assert.equals(
      '/src/node_modules/nanoid/index.d.ts',
      map:to_app_alias(ROOT .. '/node_modules/nanoid/index.d.ts')
    )
  end)

  it('has no answer for a path outside every alias', function()
    assert.is_nil(map:to_app_alias(ROOT .. '/src/main.ts'))
    assert.is_nil(map:to_app_alias(ROOT .. '/node_modules2/x'))
    assert.is_nil(map:to_app_alias('/opt/rift/clangd/bin/clangd'))
  end)

  it('keeps aliases out of the host mapping: they have no host path', function()
    assert.is_nil(map:to_host(ROOT .. '/node_modules/nanoid/index.d.ts'))
    assert.equals('/cache/bin/clangd/bin/clangd', map:to_host('/opt/rift/clangd/bin/clangd'))
    assert.equals(1, #map:mounts())
  end)

  it('takes the longest alias', function()
    local nested = path.new({
      { type = 'alias', destination = '/w', alias = '/a' },
      { type = 'alias', destination = '/w/deep', alias = '/b' },
    })
    assert.equals('/b/x', nested:to_app_alias('/w/deep/x'))
    assert.equals('/a/other/x', nested:to_app_alias('/w/other/x'))
  end)

  it('skips an alias entry that is missing a side', function()
    local partial = path.new({ { type = 'alias', destination = '/w' } })
    assert.is_nil(partial:to_app_alias('/w/x'))
  end)
end)

describe('rift.path.under', function()
  it('matches a path against itself and its descendants', function()
    assert.is_true(path.under('/app', '/app'))
    assert.is_true(path.under('/app/src/main.py', '/app'))
  end)

  it('compares on component boundaries, not characters', function()
    assert.is_false(path.under('/app2/x', '/app'))
    assert.is_false(path.under('/apple', '/app'))
  end)

  it('treats / as covering everything', function()
    assert.is_true(path.under('/usr/lib', '/'))
  end)

  it('normalises both sides first', function()
    assert.is_true(path.under('/app/./src/../src/main.py', '/app/'))
    assert.is_false(path.under('/app', '/app/src'))
  end)
end)
