"""PyInstaller entry point for the app's private WebRTC child."""
from multiprocessing import freeze_support

if __name__ == "__main__":
    freeze_support()
    from client.bridge.peer import cli

    cli()
