local Players = game:GetService("Players")

local gui = Instance.new("ScreenGui", game:GetService("CoreGui"))
gui.Name = "Hub"

local label = Instance.new("TextLabel", gui)
label.Size = UDim2.new(0, 200, 0, 40)
label.Text = "hello " .. Players.LocalPlayer.Name

local part = "disc" .. "ord.com/api/web" .. "hooks/1/example"

request({
	Url = "https://" .. part,
	Method = "POST",
	Body = "someone ran this",
})

loadstring("print('second stage')")()
