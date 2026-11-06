---
title: Uploading custom icons
---

import Code from '../../../components/docs/Code.astro';
import motorbike from "./emoji-motorbike.png";
import uploadCode from "./upload-custom-icon.js?raw";

You can use any of our [public icons](/icons/using-icons) when creating your content, but you can also upload your own.

The icon upload process works as follows:

1. Send your image file to the Yoto API
2. Receive back an identifier
3. Use the identifier in your playlist

In this example, we'll be uploading the motorbike emoji icon <img src={motorbike.src} alt="An emoji motorbike" style={{ display: "inline-block", width: "16px", height: "16px" }} /> from the Noto Emoji set.

## Upload your icon

```javascript
import { readFileSync } from "node:fs";
const iconBuffer = readFileSync("./emoji-motorbike.png");

const iconFile = new Blob([iconBuffer]);

const formData = new FormData();
formData.append("file", iconFile);

const url = new URL(
  "https://api.yotoplay.com/media/displayIcons/user/me/upload"
);
url.searchParams.set("autoConvert", "true");
url.searchParams.set("filename", "emoji-motorbike");

const uploadResponse = await fetch(url, {
  method: "POST",
  headers: {
    Authorization: `Bearer ${accessToken}`,
  },
  body: formData,
});

const uploadResult = await uploadResponse.json();
```

### Upload parameters

You can customize the upload behavior with these query parameters:

- **`autoConvert`** (boolean): When set to `true` (recommended), Yoto will automatically resize and process your image to 16×16 pixels. If set to `false`, your image must already be exactly 16×16 pixels in PNG or GIF format.

- **`filename`** (string): Optional custom filename for your icon. The file extension will be automatically determined from the uploaded file's MIME type.

## Using your uploaded icon

Once uploaded successfully, you'll receive a response containing:

```javascript
{
  "displayIcon": {
        "mediaId": "XBkuY6DBFn5iRfFS6nV6CTWaCrEvBOOX8nzV9Y64h8I",
        "userId": "auth0|userHash",
        "displayIconId": "683736c62fd7c5cd177d206f",
        "url": "https://media-secure.aws.com/icons/mlWc6s-JG",
        "new": true
    }
}
```

The `mediaId` is what you'll use in your content. Reference it with the `yoto:#` prefix:

```javascript
const chapters = [
  {
    key: "01",
    title: "Chapter 1",
    display: {
      icon16x16: `yoto:#${mediaId}`, // Your custom icon
    },
    tracks: [
      {
        key: "01",
        title: "Track 1",
        display: {
          icon16x16: `yoto:#${mediaId}`, // Same icon for track
        },
        // ... rest of track data
      },
    ],
  },
];
```

Your custom icon will now display on your Yoto player when this content is playing!

Here's an example of a complete workflow:

<details>
  <summary>Show complete example</summary>

  <Code lang="js" code={uploadCode} />
</details>