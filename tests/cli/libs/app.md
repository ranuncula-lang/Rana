# cli/libs/app/main.rana

## Namespace `Main`

### `p`

```
Main.p: Geo.Point
```

### `main`

```
Main.main: Eff {Io} Unit
```
# cli/libs/app/../geo-lib/geo.rana

## Namespace `Geo`

### `Point`

```
Geo.Point: Type
Geo.Point: Num -> Num -> Geo.Point
```

### `dist2`

```
Geo.dist2: Geo.Point -> Num
```

The squared distance from the origin.
# cli/libs/app/../json/json.rana

## Namespace `Json`

### `quote`

```
Json.quote: a -> Text   ;; required implementations: display: a -> Text
```

A JSON string.
