---
title: Uploading animated GIFs
---

import Code from '../../../components/docs/Code.astro';
import animatedGif from './animated.gif';
import uploadCode from './upload-animated-gif.js?raw';

You can use any of our [public icons](/icons/using-icons) when creating your content, but you can also upload your own animated GIFs.

In this example, we'll be uploading this animated GIF <img src={animatedGif.src} alt="An animated GIF icon" style={{ display: "inline-block", width: "16px", height: "16px" }} />.

The animated GIF upload process works exactly the same as [uploading custom icons](/icons/uploading-icons)

## Preparing your animated GIF

Here are the requirements for animated GIFs

- Must be exactly **16×16 pixels** in dimensions
- Must be in GIF or PNG format

Unlike regular icons, animated GIFs cannot use `autoConvert=true` because the conversion process would remove the animation and convert it to a static PNG.

If your GIF doesn't meet these requirements, you'll receive a validation error.

## Upload your animated GIF

```javascript
import { readFileSync } from 'node:fs';
const gifBuffer = readFileSync('./animated-icon.gif');

const gifFile = new Blob([gifBuffer], { type: 'image/gif' });

const url = `https://api.yotoplay.com/media/displayIcons/user/me/upload?autoConvert=false&filename=animated-icon`;

const uploadResponse = await fetch(url, {
  method: 'POST',
  headers: {
    Authorization: `Bearer ${accessToken}`,
    'Content-Type': 'image/gif',
  },
  body: gifFile,
});

const uploadResult = await uploadResponse.json();
```

### Upload parameters for animated GIFs

When uploading animated GIFs, you must use these specific parameters:

- **`autoConvert`** (boolean): **Must be set to `false`** for animated GIFs. When `false`, the server will validate that your GIF is exactly 16×16 pixels and preserve the animation.

- **`filename`** (string): Optional custom filename for your animated icon. The `.gif` extension will be automatically determined from the uploaded file's MIME type.

If your GIF doesn't meet these requirements, you'll receive a validation error.

## Using your uploaded animated GIF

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

Now you can use the `mediaId` whenever you need to reference the animated GIF icon.

## Tips for creating animated GIF icons

- Keep animations simple and subtle
- Use a limited color palette so that it displays nicely on your Yoto player
- Consider the animation speed, too fast can be distracting, and too slow can look laggy

Here's an example of a complete workflow:

<details>
  <summary>Show complete example</summary>

  <Code lang="js" code={uploadCode} />
</details>