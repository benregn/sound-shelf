---
title: Using Icons
---

import Code from '../../../components/docs/Code.astro';
import Icons from './Icons.tsx';
import icons from './icons.json';
import { Image } from 'astro:assets';
import YotoMiniImage from './yoto-mini-with-icon.png';

<div style="display: flex;align-items: center;">
  <p style="max-width: 400px;">
    When a specific audio track is playing, a "pixel art" icon is displayed on
    the player.
  </p>
  <Image
    src={YotoMiniImage}
    alt="Yoto Mini with Icon"
    width="200"
    height="200"
  />
</div>

When creating your own cards, you can choose which icons get displayed too. You can [upload your own icon](/icons/uploading-icons), or use of one of the icons from the public list below.

At minimum, you need to set an icon for each chapter, as each track will default to its chapter's icon.

Each chapter must have a `display` property set to an object with an `icon16x16` key.

The `icon16x16` key is in the format of `yoto:id`. You can find all of our public icons with their ID[^1] in the list below.

[^1]: The ID is the sha256 hash of the icon.

<Icons client:load />

## Full icon list

<details>
  <summary>Open for a list of all the available icons</summary>

  <Code code={icons
    .filter((icon) => {
      return icon.title;
    })
    .map((icon) => {
      return `- ${icon.title}: \`yoto:#${icon.mediaId}\``;
    })
    .join('\n')}>
  </Code> 
</details>