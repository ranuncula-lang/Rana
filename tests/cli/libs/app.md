# cli/libs/app/main.rncl

## Namespace `Main`

### `p`

```
Main.p: Geo.Point
```

### `main`

```
Main.main: Eff {Io} Unit
```
# cli/libs/app/../geo-lib/geo.rncl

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
# cli/libs/app/../json/json.rncl

## Namespace `Json`

### `quote`

```
Json.quote: a -> Text   ;; required implementations: display: a -> Text
```

A JSON string.
