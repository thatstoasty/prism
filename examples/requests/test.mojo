from std.python import Python


def main() raises:
    var requests = Python.import_module("requests")
    var response = requests.get("https://catfact.ninja/fact")
    var body = response.json()
    if response.status_code != 200:
        print(body)
        raise Error("Request failed!")

    print(body["fact"])
