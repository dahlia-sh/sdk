<div align=center>

![DahliaBanner|690x155](/brand/dahlia-banner.png)
## [Dahlia | Session replay for Roblox](https://dahlia.sh)
Integrated recording for analytics, moderation or gameplay, set up in under a minute

[<img src="/brand/get-started-badge.png" height=32>](https://dahlia.sh/onboarding)

</div>
<br>


This repo holds the SDK, installer and updater for Dahlia. 

Start using the module with:

```luau
local Dahlia = require(path.to.Dahlia)
Dahlia.start({
    endpoint = "https://api.dahlia.sh",
    key = "your-game-key"
})
```

Everything in this repo is licensed under MIT.