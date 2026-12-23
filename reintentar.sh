#!/usr/bin/env bash
# =============================================================================
#  Intenta crear un servidor gratuito de Oracle durante MAX_MINUTOS.
#  En cada vuelta prueba, en este orden:
#    1) ARM  VM.Standard.A1.Flex   (OCPUS / MEMORIA_GB)       -> INTENTAR_ARM
#    2) AMD  VM.Standard.E2.1.Micro (1/8 OCPU, 1 GB, fijo)      -> INTENTAR_AMD
#  Se detiene en cuanto obtiene cualquiera de los dos.
#  Lo ejecuta GitHub Actions (ver .github/workflows/oracle-reintento.yml).
#
#  Nota: el repositorio es público, así que este script NO imprime
#  identificadores (OCIDs) ni la IP del servidor en los logs.
# =============================================================================
set -uo pipefail

NOMBRE="${NOMBRE:-mi-demo}"
OCPUS="${OCPUS:-1}"
MEMORIA_GB="${MEMORIA_GB:-2}"
DISCO_GB="${DISCO_GB:-50}"
ESPERA_SEG="${ESPERA_SEG:-60}"
MAX_MINUTOS="${MAX_MINUTOS:-28}"
INTENTAR_ARM="${INTENTAR_ARM:-true}"
INTENTAR_AMD="${INTENTAR_AMD:-true}"
LLAVE_PUB="${LLAVE_PUB:-$HOME/oracle_demo.pub}"
COMPARTMENT="${OCI_TENANCY:-}"

SHAPE_ARM="VM.Standard.A1.Flex"
SHAPE_AMD="VM.Standard.E2.1.Micro"

salida()  { if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "$1" >> "$GITHUB_OUTPUT"; fi; }
resumen() { if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then echo "$1" >> "$GITHUB_STEP_SUMMARY"; fi; }

if [ -z "$COMPARTMENT" ]; then echo "ERROR: falta el secret OCI_TENANCY_OCID."; exit 1; fi
if [ ! -s "$LLAVE_PUB" ];  then echo "ERROR: falta el secret SSH_PUBLIC_KEY."; exit 1; fi

echo ">> Verificando acceso a Oracle..."
AD=$(oci iam availability-domain list --compartment-id "$COMPARTMENT" \
     --query 'data[0].name' --raw-output 2>/tmp/oci_error.txt)
if [ -z "$AD" ] || [ "$AD" = "null" ]; then
    echo "ERROR: no se pudo conectar a Oracle. Revisa los secrets (OCIDs, fingerprint y llave privada)."
    head -c 600 /tmp/oci_error.txt; echo
    exit 1
fi
echo "   OK"

# Busca la imagen más reciente de Ubuntu 24.04 compatible con un shape
buscar_imagen() {
    oci compute image list --compartment-id "$COMPARTMENT" \
        --operating-system "Canonical Ubuntu" --operating-system-version "24.04" \
        --shape "$1" --sort-by TIMECREATED --sort-order DESC --all 2>/dev/null \
        | jq -r '[.data[]? | select(."display-name" | test("Minimal") | not)][0].id // empty'
}

if [ "$INTENTAR_ARM" = "true" ]; then
    echo ">> Buscando imagen Ubuntu 24.04 para ARM..."
    IMAGEN_ARM=$(buscar_imagen "$SHAPE_ARM")
    if [ -z "$IMAGEN_ARM" ]; then echo "   no encontrada, se omite ARM"; INTENTAR_ARM=false; else echo "   OK"; fi
fi
if [ "$INTENTAR_AMD" = "true" ]; then
    echo ">> Buscando imagen Ubuntu 24.04 para AMD..."
    IMAGEN_AMD=$(buscar_imagen "$SHAPE_AMD")
    if [ -z "$IMAGEN_AMD" ]; then echo "   no encontrada, se omite AMD"; INTENTAR_AMD=false; else echo "   OK"; fi
fi
if [ "$INTENTAR_ARM" != "true" ] && [ "$INTENTAR_AMD" != "true" ]; then
    echo "ERROR: no hay ningún tipo de servidor disponible para intentar."
    exit 1
fi

echo ">> Buscando subred pública..."
SUBNETS_JSON=$(oci network subnet list --compartment-id "$COMPARTMENT" --all 2>/dev/null)
[ -z "$SUBNETS_JSON" ] && SUBNETS_JSON='{"data":[]}'
SUBNET=$(echo "$SUBNETS_JSON" \
    | jq -r '[.data[]? | select(."prohibit-public-ip-on-vnic" == false)][0].id // empty')
if [ -z "$SUBNET" ]; then
    echo "ERROR: no hay subred pública. Créala en la consola:"
    echo "Networking -> Virtual cloud networks -> Start VCN Wizard -> Create VCN with Internet Connectivity"
    exit 1
fi
echo "   OK"

# ¿Ya existe? (evita duplicados)
EXISTE=$(oci compute instance list --compartment-id "$COMPARTMENT" \
    --display-name "$NOMBRE" --all 2>/dev/null \
    | jq -r '[.data[]? | select(."lifecycle-state" != "TERMINATED")] | length')
if [ "${EXISTE:-0}" -gt 0 ]; then
    echo ">> Ya existe una instancia llamada '$NOMBRE'. No se crea otra."
    salida "creada=true"
    salida "tipo=existente"
    resumen "### ✅ La instancia '$NOMBRE' ya existe en Oracle"
    exit 0
fi

# Intenta lanzar un shape. Devuelve: 0 creada | 1 sin capacidad | 2 limitar ritmo | 3 error de ese shape
lanzar() {
    local shape="$1" imagen="$2"
    local extra=()
    if [ "$shape" = "$SHAPE_ARM" ]; then
        extra=(--shape-config "{\"ocpus\": $OCPUS, \"memoryInGBs\": $MEMORIA_GB}")
    fi
    oci compute instance launch \
        --compartment-id "$COMPARTMENT" \
        --availability-domain "$AD" \
        --shape "$shape" "${extra[@]}" \
        --image-id "$imagen" \
        --subnet-id "$SUBNET" \
        --assign-public-ip true \
        --boot-volume-size-in-gbs "$DISCO_GB" \
        --display-name "$NOMBRE" \
        --ssh-authorized-keys-file "$LLAVE_PUB" > /dev/null 2>/tmp/oci_error.txt
    local codigo=$?
    ERROR=$(cat /tmp/oci_error.txt)
    if [ $codigo -eq 0 ]; then return 0; fi
    if echo "$ERROR" | grep -qiE "capacity|InternalError"; then return 1; fi
    if echo "$ERROR" | grep -qi "TooManyRequests"; then return 2; fi
    return 3
}

exito() {
    echo "¡CREADA!"
    salida "creada=true"
    salida "tipo=$1"
    resumen "### ✅ ¡Servidor '$NOMBRE' creado en Oracle ($1)!"
    resumen "Entra a la consola de Oracle → Compute → Instances para ver la IP pública."
    exit 0
}

echo ""
[ "$INTENTAR_ARM" = "true" ] && echo ">> ARM: $OCPUS OCPU / $MEMORIA_GB GB"
[ "$INTENTAR_AMD" = "true" ] && echo ">> AMD: 1/8 OCPU / 1 GB (E2.1.Micro)"
echo ">> Intentando cada $ESPERA_SEG s durante $MAX_MINUTOS min."

FIN=$((SECONDS + MAX_MINUTOS * 60))
VUELTA=0
while [ "$SECONDS" -lt "$FIN" ]; do
    VUELTA=$((VUELTA + 1))
    ESPERA="$ESPERA_SEG"

    for TIPO in ARM AMD; do
        if [ "$TIPO" = "ARM" ]; then
            [ "$INTENTAR_ARM" = "true" ] || continue
            SHAPE="$SHAPE_ARM"; IMAGEN="$IMAGEN_ARM"
        else
            [ "$INTENTAR_AMD" = "true" ] || continue
            SHAPE="$SHAPE_AMD"; IMAGEN="$IMAGEN_AMD"
        fi

        printf "[%s] Vuelta %d, %s... " "$(date -u '+%H:%M:%S UTC')" "$VUELTA" "$TIPO"
        lanzar "$SHAPE" "$IMAGEN"
        case $? in
            0) exito "$TIPO" ;;
            1) echo "sin capacidad" ;;
            2) echo "demasiadas peticiones"; ESPERA=$((ESPERA_SEG * 2)) ;;
            3) echo "error, se deja de intentar $TIPO:"
               echo "$ERROR" | head -c 600; echo
               if [ "$TIPO" = "ARM" ]; then INTENTAR_ARM=false; else INTENTAR_AMD=false; fi ;;
        esac
        sleep 5
    done

    if [ "$INTENTAR_ARM" != "true" ] && [ "$INTENTAR_AMD" != "true" ]; then
        echo "ERROR: ambos tipos de servidor dieron error. Revisa los mensajes de arriba."
        exit 1
    fi
    sleep "$ESPERA"
done

echo ">> Sin capacidad en esta ronda ($VUELTA vueltas). La siguiente ejecución lo vuelve a intentar."
resumen "Sin capacidad en esta ronda ($VUELTA vueltas). Se reintentará automáticamente."
exit 0
