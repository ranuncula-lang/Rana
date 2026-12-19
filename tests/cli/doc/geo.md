# cli/doc/geo.rncl

## Namespace `Geo`

### `Shape`

```
Geo.Shape: Type
Geo.Rect: Float -> Float -> Geo.Shape
Geo.Circle: Float -> Geo.Shape
```

Shapes on a plane.
There are rectangles and circles.

### `area`

```
Geo.area: Geo.Shape -> Float
```

Area of a shape

### `perimeter`

```
Geo.perimeter: Geo.Shape -> Float
```

### `scale`

```
Geo.scale: Float -> Geo.Shape -> Geo.Shape
```
