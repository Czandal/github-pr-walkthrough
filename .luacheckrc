std = "luajit"
globals = { "vim" }
max_line_length = 120
files["tests"] = {
  globals = { "describe", "it", "eq", "truthy", "wait_for" },
  max_line_length = false,
}
