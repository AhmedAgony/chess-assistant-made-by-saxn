-- Chess Coach Overlay v1.2
-- Read-only helper for the Roblox chess board described in ChessTestHandlerV2.8.
-- Uses the live Stockfish Online API (maximum supported depth 15); it does NOT send chess moves.
-- Executor must support HTTP requests (request / http_request / syn.request).

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")
local TweenService = game:GetService("TweenService")
local HttpService = game:GetService("HttpService")
local RunService = game:GetService("RunService")
local LocalPlayer = Players.LocalPlayer

local ChessEvents = ReplicatedStorage:WaitForChild("RemoteEvents"):WaitForChild("ChessEvents")
local ChessConnector = ChessEvents:WaitForChild("ChessConnector")
local ChessRequest = ChessEvents:WaitForChild("ChessRequest")

local function findBoard()
    local pg = LocalPlayer:WaitForChild("PlayerGui")
    for _, gui in ipairs(pg:GetDescendants()) do
        if gui.Name == "MainChessBoard" and gui:IsA("GuiObject") then
            return gui
        end
    end
end

local BoardGui = findBoard()
if not BoardGui then
    warn("[ChessCoach] MainChessBoard not found. Open the chess board first.")
    return
end

local function getLocalColor()
    local char = LocalPlayer.Character
    local hum = char and char:FindFirstChildOfClass("Humanoid")
    local seat = hum and hum.SeatPart
    if seat then
        local n = seat.Name:lower()
        if n:find("white") then return "White" end
        if n:find("black") then return "Black" end
    end
    return nil
end

local function findSquares()
    local result = {}
    for _, obj in ipairs(BoardGui:GetDescendants()) do
        if obj:IsA("GuiObject") and obj.Name:upper():match("^[A-H][1-8]$") then
            result[obj.Name:upper()] = obj
        end
    end
    return result
end

local Squares = findSquares()
local Board = {} -- Board[rank][file] = {kind=..., color=..., hasMoved=...}
for rank = 1, 8 do Board[rank] = {} end
local LocalColor = getLocalColor()
local Enabled = true
local Busy = false
local LastRequest = 0
local LastMove = ""
local EnPassant = "-"
local HalfmoveClock = 0
local FullmoveNumber = 1

local function normalizeKind(kind)
    local aliases = {Horse="Knight", Bischop="Bishop", Castle="Rook"}
    kind = aliases[kind] or kind
    local map = {Pawn="p", Knight="n", Bishop="b", Rook="r", Queen="q", King="k"}
    return map[kind]
end

local function clearBoard()
    for r = 1, 8 do
        for f = 1, 8 do Board[r][f] = nil end
    end
end

local function readSnapshot(raw)
    if type(raw) ~= "table" then return false end
    clearBoard()
    local pieces = {}
    if #raw > 0 then
        pieces = raw
    else
        for r = 1, 8 do
            for c = 1, 8 do
                local p = raw[r] and raw[r][c]
                if type(p) == "table" then
                    table.insert(pieces, {r=r, c=c, color=p.color, kind=p.kind, hasMoved=p.hasMoved})
                end
            end
        end
    end
    for _, p in ipairs(pieces) do
        local r, c = tonumber(p.r), tonumber(p.c)
        local k = normalizeKind(p.kind)
        if r and c and r >= 1 and r <= 8 and c >= 1 and c <= 8 and k and (p.color == "White" or p.color == "Black") then
            -- ChessTestHandler maps server column 1..8 to files h..a.
            local file = 9 - c
            Board[r][file] = {kind=k, color=p.color, hasMoved=p.hasMoved == true}
        end
    end
    return true
end

local function parseSquare(s)
    if type(s) ~= "string" or not s:upper():match("^[A-H][1-8]$") then return nil end
    s = s:lower()
    return tonumber(s:sub(2)), string.byte(s:sub(1,1)) - 96
end

local function trackMoveMetadata(fromSq, toSq, moverColor)
    local fr, ff = parseSquare(fromSq)
    local tr, tf = parseSquare(toSq)
    if not fr or not tr then return end
    local moving = Board[fr][ff]
    local captured = Board[tr][tf]
    EnPassant = "-"
    if moving and moving.kind == "p" and math.abs(tr - fr) == 2 then
        local epRank = (tr + fr) / 2
        EnPassant = string.char(96 + tf) .. tostring(epRank)
    end
    if not moving or moving.kind == "p" or captured then HalfmoveClock = 0 else HalfmoveClock += 1 end
    if moverColor == "Black" then FullmoveNumber += 1 end
end

local function applyMove(fromSq, toSq, promotion)
    local fr, ff = parseSquare(fromSq)
    local tr, tf = parseSquare(toSq)
    if not fr or not tr then return end
    local piece = Board[fr][ff]
    if not piece then return end
    Board[fr][ff] = nil
    if promotion and type(promotion) == "string" then
        local promoted = normalizeKind(promotion)
        if promoted then piece.kind = promoted end
    elseif piece.kind == "p" and (tr == 1 or tr == 8) then
        piece.kind = "q"
    end
    piece.hasMoved = true
    Board[tr][tf] = piece
    -- Castling rook shift.
    if piece.kind == "k" and math.abs(tf - ff) == 2 then
        if tf > ff then
            Board[tr][6] = Board[tr][8]; Board[tr][8] = nil
            if Board[tr][6] then Board[tr][6].hasMoved = true end
        else
            Board[tr][4] = Board[tr][1]; Board[tr][1] = nil
            if Board[tr][4] then Board[tr][4].hasMoved = true end
        end
    end
end

local function buildFEN(sideToMove)
    local ranks = {}
    for r = 8, 1, -1 do
        local row, empty = "", 0
        for f = 1, 8 do
            local p = Board[r][f]
            if not p then
                empty += 1
            else
                if empty > 0 then row ..= tostring(empty); empty = 0 end
                local ch = p.kind
                if p.color == "White" then ch = string.upper(ch) end
                row ..= ch
            end
        end
        if empty > 0 then row ..= tostring(empty) end
        table.insert(ranks, row)
    end
    local castling = ""
    local function unmoved(color, rank, file, kind)
        local p = Board[rank][file]
        return p and p.color == color and p.kind == kind and not p.hasMoved
    end
    if unmoved("White",1,5,"k") then
        if unmoved("White",1,8,"r") then castling ..= "K" end
        if unmoved("White",1,1,"r") then castling ..= "Q" end
    end
    if unmoved("Black",8,5,"k") then
        if unmoved("Black",8,8,"r") then castling ..= "k" end
        if unmoved("Black",8,1,"r") then castling ..= "q" end
    end
    if castling == "" then castling = "-" end
    local active = sideToMove == "Black" and "b" or "w"
    -- En-passant and move counters are tracked from MoveMade events where available.
    return table.concat(ranks, "/") .. " " .. active .. " " .. castling .. " " .. EnPassant .. " " .. tostring(HalfmoveClock) .. " " .. tostring(FullmoveNumber)
end

local function urlEncode(s)
    return (s:gsub("([^%w%-_%.~])", function(c) return string.format("%%%02X", string.byte(c)) end))
end

local httpRequest = (syn and syn.request) or (http and http.request) or request or http_request

local function queryStockfish(fen)
    if not httpRequest then
        return nil, "Executor HTTP request is unavailable"
    end
    -- Stockfish Online REST API, depth 14 (service maximum is 15).
    local url = "https://stockfish.online/api/s/v2.php?fen=" .. urlEncode(fen) .. "&depth=15"
    local ok, response = pcall(function()
        return httpRequest({Url=url, Method="GET", Headers={ ["Accept"]="application/json" }})
    end)
    if not ok or type(response) ~= "table" then return nil, "Stockfish HTTP request failed" end
    local status = response.StatusCode or response.Status or 0
    if status ~= 200 then return nil, "Stockfish service HTTP " .. tostring(status) end
    local decodedOk, data = pcall(function() return HttpService:JSONDecode(response.Body or "") end)
    if not decodedOk or type(data) ~= "table" or data.success ~= true then
        return nil, (type(data) == "table" and data.data) or "Stockfish could not analyze this FEN"
    end
    local rawMove = tostring(data.bestmove or "")
    local best = rawMove:match("bestmove%s+([a-h][1-8][a-h][1-8][qrbn]?)")
        or rawMove:match("^([a-h][1-8][a-h][1-8][qrbn]?)")
    if not best then return nil, "Stockfish returned no best move" end
    local eval = data.mate ~= nil and ("Mate " .. tostring(data.mate))
        or (data.evaluation ~= nil and (string.format("%.2f", data.evaluation) .. " pawns") or "Stockfish")
    return {from=best:sub(1,2):upper(), to=best:sub(3,4):upper(), eval=eval, depth=15}
end

-- Compact responsive overlay.
local old = game:GetService("CoreGui"):FindFirstChild("ChessCoachOverlay")
if old then old:Destroy() end
local ScreenGui = Instance.new("ScreenGui")
ScreenGui.Name = "ChessCoachOverlay"
ScreenGui.ResetOnSpawn = false
ScreenGui.IgnoreGuiInset = true
ScreenGui.DisplayOrder = 9999
ScreenGui.Parent = game:GetService("CoreGui")

local Panel = Instance.new("Frame")
Panel.Name = "Panel"
Panel.Size = UDim2.fromOffset(218, 104)
Panel.Position = UDim2.new(1, -232, 0, 90)
Panel.BackgroundColor3 = Color3.fromRGB(19, 23, 32)
Panel.BackgroundTransparency = 0.08
Panel.BorderSizePixel = 0
Panel.Parent = ScreenGui
Instance.new("UICorner", Panel).CornerRadius = UDim.new(0, 10)
local Stroke = Instance.new("UIStroke", Panel)
Stroke.Color = Color3.fromRGB(75, 155, 255); Stroke.Transparency = 0.45

local Header = Instance.new("TextButton")
Header.Size = UDim2.new(1, 0, 0, 27)
Header.BackgroundColor3 = Color3.fromRGB(31, 39, 54)
Header.Text = "  CHESS COACH   •   drag"
Header.TextColor3 = Color3.fromRGB(235, 242, 255)
Header.Font = Enum.Font.GothamBold; Header.TextSize = 10
Header.TextXAlignment = Enum.TextXAlignment.Left
Header.Parent = Panel
Instance.new("UICorner", Header).CornerRadius = UDim.new(0, 9)

local Status = Instance.new("TextLabel")
Status.BackgroundTransparency = 1
Status.Position = UDim2.fromOffset(10, 33)
Status.Size = UDim2.new(1, -20, 0, 25)
Status.Font = Enum.Font.Gotham
Status.TextSize = 10
Status.TextColor3 = Color3.fromRGB(190, 202, 220)
Status.TextXAlignment = Enum.TextXAlignment.Left
Status.TextWrapped = true
Status.Text = "Waiting for opponent's move..."
Status.Parent = Panel

local Best = Instance.new("TextLabel")
Best.BackgroundTransparency = 1
Best.Position = UDim2.fromOffset(10, 59)
Best.Size = UDim2.new(1, -20, 0, 20)
Best.Font = Enum.Font.GothamBold
Best.TextSize = 14
Best.TextColor3 = Color3.fromRGB(115, 220, 160)
Best.TextXAlignment = Enum.TextXAlignment.Left
Best.Text = "Best: --"
Best.Parent = Panel

local Toggle = Instance.new("TextButton")
Toggle.Size = UDim2.fromOffset(62, 20)
Toggle.Position = UDim2.new(1, -72, 1, -25)
Toggle.BackgroundColor3 = Color3.fromRGB(53, 112, 190)
Toggle.TextColor3 = Color3.new(1,1,1)
Toggle.Font = Enum.Font.GothamBold; Toggle.TextSize = 9
Toggle.Text = "PAUSE"
Toggle.Parent = Panel
Instance.new("UICorner", Toggle).CornerRadius = UDim.new(0, 6)

local Close = Instance.new("TextButton")
Close.Size = UDim2.fromOffset(23, 21)
Close.Position = UDim2.new(1, -27, 0, 3)
Close.BackgroundTransparency = 1
Close.Text = "×"; Close.TextColor3 = Color3.fromRGB(255, 150, 150)
Close.Font = Enum.Font.GothamBold; Close.TextSize = 18
Close.Parent = Header

local Reopen = Instance.new("TextButton")
Reopen.Size = UDim2.fromOffset(46, 30)
Reopen.Position = UDim2.new(1, -56, 0, 90)
Reopen.BackgroundColor3 = Color3.fromRGB(25, 35, 50)
Reopen.Text = "♟ AI"; Reopen.TextColor3 = Color3.fromRGB(125, 230, 175)
Reopen.Font = Enum.Font.GothamBold; Reopen.TextSize = 11
Reopen.Visible = false; Reopen.Parent = ScreenGui
Instance.new("UICorner", Reopen).CornerRadius = UDim.new(0, 8)

-- Arrow layer aligned to the board's own absolute rectangle.
local ArrowLayer = Instance.new("Frame")
ArrowLayer.Name = "ChessCoachArrowLayer"
ArrowLayer.BackgroundTransparency = 1
ArrowLayer.BorderSizePixel = 0
ArrowLayer.ClipsDescendants = false
ArrowLayer.ZIndex = 90
ArrowLayer.Parent = ScreenGui

local ArrowLine = Instance.new("Frame")
ArrowLine.Name = "BestMoveLine"
ArrowLine.AnchorPoint = Vector2.new(0, 0.5)
ArrowLine.BackgroundColor3 = Color3.fromRGB(238, 72, 62)
ArrowLine.BackgroundTransparency = 0.28
ArrowLine.BorderSizePixel = 0
ArrowLine.ZIndex = 90
ArrowLine.Visible = false
ArrowLine.Parent = ArrowLayer
Instance.new("UICorner", ArrowLine).CornerRadius = UDim.new(1, 0)

local ArrowHead = Instance.new("TextLabel")
ArrowHead.Name = "BestMoveArrowHead"
ArrowHead.BackgroundTransparency = 1
ArrowHead.Size = UDim2.fromOffset(58, 58)
ArrowHead.AnchorPoint = Vector2.new(0.5, 0.5)
ArrowHead.Text = "▶"
ArrowHead.Font = Enum.Font.GothamBlack
ArrowHead.TextSize = 55
ArrowHead.TextColor3 = Color3.fromRGB(238, 72, 62)
ArrowHead.TextTransparency = 0.08
ArrowHead.ZIndex = 91
ArrowHead.Visible = false
ArrowHead.Parent = ArrowLayer

local OriginGlow = Instance.new("Frame")
OriginGlow.Name = "BestMoveOrigin"
OriginGlow.AnchorPoint = Vector2.new(0.5, 0.5)
OriginGlow.BackgroundColor3 = Color3.fromRGB(238, 72, 62)
OriginGlow.BackgroundTransparency = 0.72
OriginGlow.BorderSizePixel = 0
OriginGlow.ZIndex = 89
OriginGlow.Visible = false
OriginGlow.Parent = ArrowLayer
Instance.new("UICorner", OriginGlow).CornerRadius = UDim.new(0, 6)

local TargetGlow = Instance.new("Frame")
TargetGlow.Name = "BestMoveTarget"
TargetGlow.AnchorPoint = Vector2.new(0.5, 0.5)
TargetGlow.BackgroundColor3 = Color3.fromRGB(238, 72, 62)
TargetGlow.BackgroundTransparency = 0.78
TargetGlow.BorderSizePixel = 0
TargetGlow.ZIndex = 88
TargetGlow.Visible = false
TargetGlow.Parent = ArrowLayer
Instance.new("UICorner", TargetGlow).CornerRadius = UDim.new(0, 6)

local function setStatus(s) Status.Text = s end
local function hideArrow()
    ArrowLine.Visible = false; ArrowHead.Visible = false; OriginGlow.Visible = false; TargetGlow.Visible = false
end
local function toViewSquare(square)
    if LocalColor ~= "Black" then return square end
    local rank = tonumber(square:sub(2))
    local file = string.byte(square:sub(1,1)) - 96
    return string.char(96 + (9 - file)) .. tostring(9 - rank)
end

local function drawArrow(fromSq, toSq)
    fromSq, toSq = toViewSquare(fromSq), toViewSquare(toSq)
    local a, b = Squares[fromSq], Squares[toSq]
    if not (a and b and a.Parent and b.Parent and BoardGui.Parent) then
        setStatus("Can't locate " .. fromSq .. " → " .. toSq .. " on board")
        hideArrow()
        return false
    end

    local boardPos = BoardGui.AbsolutePosition
    local boardSize = BoardGui.AbsoluteSize
    if boardSize.X <= 0 or boardSize.Y <= 0 then return false end

    ArrowLayer.Position = UDim2.fromOffset(
        boardPos.X - ScreenGui.AbsolutePosition.X,
        boardPos.Y - ScreenGui.AbsolutePosition.Y
    )
    ArrowLayer.Size = UDim2.fromOffset(boardSize.X, boardSize.Y)

    local p1 = (a.AbsolutePosition + a.AbsoluteSize * 0.5) - boardPos
    local p2 = (b.AbsolutePosition + b.AbsoluteSize * 0.5) - boardPos
    local delta = p2 - p1
    local distance = delta.Magnitude
    if distance < 4 then return false end

    local angle = math.deg(math.atan2(delta.Y, delta.X))
    local cell = math.min(a.AbsoluteSize.X, a.AbsoluteSize.Y)
    local shaftWidth = math.clamp(cell * 0.19, 10, 24)
    local headSize = math.clamp(cell * 0.72, 34, 66)
    local headLength = headSize * 0.72

    ArrowLine.Position = UDim2.fromOffset(p1.X, p1.Y)
    ArrowLine.Size = UDim2.fromOffset(math.max(0, distance - headLength * 0.66), shaftWidth)
    ArrowLine.Rotation = angle

    ArrowHead.Size = UDim2.fromOffset(headSize, headSize)
    ArrowHead.Position = UDim2.fromOffset(p2.X, p2.Y)
    ArrowHead.Rotation = angle

    OriginGlow.Position = UDim2.fromOffset(p1.X, p1.Y)
    OriginGlow.Size = UDim2.fromOffset(cell * 0.82, cell * 0.82)
    TargetGlow.Position = UDim2.fromOffset(p2.X, p2.Y)
    TargetGlow.Size = UDim2.fromOffset(cell * 0.82, cell * 0.82)

    ArrowLine.Visible = true
    ArrowHead.Visible = true
    OriginGlow.Visible = true
    TargetGlow.Visible = true
    return true
end

local function analyze(sideToMove)
    if not Enabled or Busy then return end
    if not LocalColor then LocalColor = getLocalColor() end
    if not LocalColor then setStatus("Sit at White Seat / Black Seat first"); return end
    if sideToMove ~= LocalColor then return end
    if os.clock() - LastRequest < 1.5 then return end
    LastRequest = os.clock(); Busy = true
    hideArrow(); Best.Text = "Best: ..."; setStatus("Stockfish is thinking...")
    local fen = buildFEN(sideToMove)
    task.spawn(function()
        local result, err = queryStockfish(fen)
        Busy = false
        if not Enabled or not Panel.Parent then return end
        if not result then
            Best.Text = "Best: --"
            setStatus(err or "No analysis available")
            return
        end
        Best.Text = "Best: " .. result.from .. " → " .. result.to
        setStatus("Eval " .. result.eval .. (result.depth and ("  •  depth " .. tostring(result.depth)) or ""))
        drawArrow(result.from, result.to)
    end)
end

local function handleEvent(arg0, eventName, data)
    LocalColor = getLocalColor() or LocalColor
    if type(arg0) ~= "table" or not arg0[LocalPlayer.Name] then return end
    if type(eventName) ~= "string" then return end
    if eventName == "BoardSnapshot" and type(data) == "table" and data.board then
        readSnapshot(data.board)
        local turn = data.currentTurn
        if turn == LocalColor then analyze(turn) end
    elseif eventName == "MoveMade" and type(data) == "table" then
        local moverColor = data.moverColor
        if not moverColor and data.mover == LocalPlayer.Name then moverColor = LocalColor end
        if data.from and data.to then
            trackMoveMetadata(data.from, data.to, moverColor)
        end
        if data.board then
            readSnapshot(data.board)
        elseif data.from and data.to then
            applyMove(data.from, data.to, data.promotion)
        end
        if moverColor and LocalColor and moverColor ~= LocalColor then
            LastMove = tostring(data.from or "") .. tostring(data.to or "")
            analyze(LocalColor)
        end
    elseif eventName == "StartGame" then
        setStatus("Game started • syncing board...")
        task.delay(0.5, function()
            pcall(function() ChessRequest:FireServer("RequestSnapshot", {}) end)
        end)
    elseif eventName == "Turn" and type(data) == "string" then
        if data == LocalColor then analyze(data) end
    elseif eventName == "EndGame" then
        hideArrow(); setStatus("Game ended")
    end
end

local eventConnection = ChessConnector.OnClientEvent:Connect(handleEvent)

-- Drag panel with mouse or touch.
local dragging, dragStart, startPos
Header.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
        dragging = true; dragStart = input.Position; startPos = Panel.Position
        input.Changed:Connect(function()
            if input.UserInputState == Enum.UserInputState.End then dragging = false end
        end)
    end
end)
UserInputService.InputChanged:Connect(function(input)
    if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
        local d = input.Position - dragStart
        Panel.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X, startPos.Y.Scale, startPos.Y.Offset + d.Y)
    end
end)

Toggle.MouseButton1Click:Connect(function()
    Enabled = not Enabled
    if Enabled then
        Toggle.Text = "PAUSE"
        setStatus("Enabled • waiting for opponent")
    else
        hideArrow(); Toggle.Text = "RESUME"
        setStatus("Paused")
    end
end)

Close.MouseButton1Click:Connect(function()
    Panel.Visible = false
    Reopen.Visible = true
end)
Reopen.MouseButton1Click:Connect(function()
    Panel.Visible = true
    Reopen.Visible = false
end)

-- Re-find squares after responsive layout / board orientation changes.
BoardGui.DescendantAdded:Connect(function()
    task.defer(function() Squares = findSquares() end)
end)
RunService.RenderStepped:Connect(function()
    if ArrowLine.Visible then
        local fromSq, toSq = Best.Text:match("([A-H][1-8])%s*→%s*([A-H][1-8])")
        if fromSq and toSq then drawArrow(fromSq, toSq) end
    end
end)

-- Initial snapshot request is read-only game-state sync.
task.delay(0.7, function()
    pcall(function() ChessRequest:FireServer("RequestSnapshot", {}) end)
end)

print("[ChessCoach] Loaded. Stockfish Online API depth 15 (service maximum); board-aligned arrow overlay; no moves are sent. Elo is not configurable through this API.")
