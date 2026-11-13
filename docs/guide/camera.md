# Use your Mac's camera in a machine

Give a Windows or Linux machine on OSMates' own engine a camera that shows what your Mac's camera sees.

## Turn the camera on

1. Open **Machine Settings… > Devices**.
2. Turn on **Camera**.

The machine gets a USB camera at once, also while it runs. The first time a machine uses it, macOS asks whether OSMates may use the camera. Click **Allow**.

In Terminal:

```sh
osmates vm set <machine> --camera
```

## Choose the Mac's camera

1. Open **Machine Settings… > Devices**.
2. Choose a camera from **Mac Camera**.

**Preferred by macOS** follows the camera macOS picks, an iPhone's Continuity Camera among them.

In Terminal:

```sh
osmates vm set <machine> --camera-device "FaceTime HD Camera"
```

## See when the camera is in use

Your Mac's camera light is on while an app in the machine uses the camera. It goes off 2 seconds after the app stops.

In the machine window, the **Camera** item in the toolbar turns green while the machine sees your camera. Its menu says what the camera does now.

## Turn the camera off

1. Open **Machine Settings… > Devices**.
2. Turn off **Camera**.

The camera leaves the machine at once. In a machine window, choose **I/O > Camera** to turn it on or off.

In Terminal:

```sh
osmates vm set <machine> --no-camera
```

## Limits

- Only Windows machines and Linux machines on OSMates' own engine have the camera.
- A new machine and every clone start with the camera off.
- Agents can't turn the camera on. While an agent drives the machine, the machine sees black.
- Apps in the machine get up to 1920 x 1080 at 30 frames a second.
- The machine sees black while macOS asks you, and after you click **Don't Allow**. Allow OSMates in **System Settings > Privacy & Security > Camera** to change it.
