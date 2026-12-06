rex.bind("ctrl+a>a", "pane.send_key", { key = "ctrl+a" })
rex.bind("ctrl+a>ctrl+a", "pane.focus_next")
rex.bind("ctrl+a>r", "client.config.reload")
rex.bind("cmd+k", "client.palette.toggle")
rex.bind("cmd+s", "session.switch")
rex.bind("cmd+b", "client.sidebar.toggle")
rex.bind("cmd+g", "pane.new_floating")

rex.bind("ctrl+a>w", "pane.go_to")
rex.bind("ctrl+a>c", "client.tab.new")
rex.bind("ctrl+a>ctrl+h", "client.tab.previous")
rex.bind("ctrl+a>ctrl+l", "client.tab.next")

-- %, | split right; ", -, _ split down on a US keyboard.
rex.bind("ctrl+a>shift+5", "pane.split.right")
rex.bind("cmd+\\", "pane.split.right")
rex.bind("ctrl+a>shift+\\", "pane.split.right")
rex.bind("ctrl+a>shift+'", "pane.split.down")
rex.bind("ctrl+a>-", "pane.split.down")
rex.bind("ctrl+a>shift+-", "pane.split.down")
rex.bind("cmd+'", "pane.split.down")

rex.bind("ctrl+a>h", "pane.focus.left")
rex.bind("ctrl+a>j", "pane.focus.down")
rex.bind("ctrl+a>k", "pane.focus.up")
rex.bind("ctrl+a>l", "pane.focus.right")
rex.bind("ctrl+a>z", "pane.zoom")
rex.bind("shift+escape", "pane.zoom")

-- Rex measures divider movement in percent, not terminal cells.
rex.bind("ctrl+a>shift+,", "pane.resize", { direction = "left", amount = 3 })
rex.bind("ctrl+a>shift+.", "pane.resize", { direction = "right", amount = 3 })

-- Rex copy mode uses v to select, Ctrl-v for a rectangle, and y to yank.
rex.bind("ctrl+a>[", "pane.copy_mode.enter")
rex.bind("ctrl+a>]", "pane.paste")
