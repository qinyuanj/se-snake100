local Dst = require("tests.support.dst")
local Transaction = {}
Transaction.__index = Transaction

function Transaction:close()
  self.world:close()
end

function Transaction:buy(request_id, product)
  local result = {}
  self.world:dispatch({ op = "buy", product = product, request_id = request_id }, result)
  assert(not result.rejected, result.rejected)
end

function Transaction:store(outcome, count)
  for _ = 1, count do self.world:dispatch({ op = "store", outcome = outcome }) end
end

function Transaction:pay(product)
  self.world:dispatch({ op = "pay", product = product })
end

function Transaction:hold_payment(product)
  self.complete = self.world:payment(product)
end

function Transaction:release_payment()
  self.complete()
end

function Transaction:action(operation)
  self.world:dispatch({ op = operation })
end

function Transaction:fail_projection(attempts)
  self.world:dispatch({ op = "fail_projection", attempts = attempts })
end

function Transaction:advance_ms(duration)
  self.world:advance(duration)
end

function Transaction:read(field)
  local result = {}
  self.world:observe(result, field)
  return tostring(result[field])
end

return function()
  local world = Dst.open({ account_id = "transaction", revives = 6 }, 201)
  return setmetatable({ world = world }, Transaction)
end
